import Foundation
import Synchronization
import Testing
@testable import Remmich

/// Real namespace SQLite and controller; no private Photos, originals, or external network.
@Suite("Display read leases survive bounded cache eviction")
@MainActor struct LocalPhotoDisplayReadLeaseTests {
    @Test func viewportWarmSelectionStaysStableWithOverlappingLargeWindows() {
        let assets = (0 ..< 200).map { index in
            TimelineAssetSummary(id: String(index), ownerID: "synthetic", capturedAt: .distantPast, uploadedAt: .distantPast,
                                 localOffsetHours: 0, mediaKind: .image, durationMilliseconds: nil, aspectRatio: 1,
                                 isFavorite: false, visibility: .timeline, livePhotoVideoID: nil, stack: nil,
                                 projectionType: nil, thumbhash: nil, thumbnailRevision: .distantPast)
        }
        let plan = TimelineResidencyPlan(newestAssets: [], viewportAssets: Array(assets.prefix(80)) + Array(assets.prefix(80)),
                                         prefetchAssets: Array(assets.dropFirst(40)))
        for _ in 0 ..< 3 {
            #expect(MediaLibraryController.sourceWarmupAssets(in: plan).map(\.id) == (0 ..< 128).map(String.init))
        }
        #expect(MediaLibraryController.sourceWarmupAssets(in: .empty).isEmpty)
    }

    @Test func viewportWarmRestoresAtMost128IdentitiesOfflineIn64ItemBatches() async throws {
        try await withDisplayLease(count: 641) { f in
            let cold = Array(f.links.dropFirst(512)), before = f.matches.revision
            let descriptors = cold.map { MediaRequestDescriptor(assetID: $0.remoteID.uuidString, updatedAt: .distantFuture,
                                                                derivative: .thumbnail, targetPixels: .init(width: 200, height: 200)) }
            try await f.matches.warmDisplaySources(descriptors, using: f.manager)
            for value in cold.prefix(128) {
                #expect(f.matches.association(assetID: value.remoteID.uuidString, revision: .distantPast) == value)
            }
            let excluded = try #require(cold.last)
            #expect(f.matches.association(assetID: excluded.remoteID.uuidString, revision: .distantPast) == nil)
            #expect(f.matches.revision == before)
            #expect(f.http.counts == [0, 0, 0, 0, 0] && f.inventory.enumerations == 0)
            #if DEBUG
                #expect(f.matches.displayLookupDiagnostics["batch.storedSourceLookup"] == 2)
            #endif
        }
    }

    @Test func viewportWarmDoesNotInventFallbackFromMissingRowsOrAnotherDisplayVersion() async throws {
        try await withDisplayLease(count: 0) { f in
            let version = Date(timeIntervalSince1970: 100), absent = UUID()
            let fact = LocalPhotoDisplaySourceFact(assetID: displayLeaseServerOnlyID, displayRevision: version,
                                                   observedAt: .now, access: .full)
            _ = try await f.store.saveSourceFact(fact, scope: f.scope, permit: LocalMediaSavePermit())
            func descriptor(_ id: UUID, _ revision: Date) -> MediaRequestDescriptor {
                .init(assetID: id.uuidString, updatedAt: revision, derivative: .thumbnail, targetPixels: .init(width: 200, height: 200))
            }
            try await f.matches.warmDisplaySources([descriptor(absent, version), descriptor(fact.assetID, version.addingTimeInterval(1))], using: f.manager)
            #expect(!f.matches.permitsImmichFallback(assetID: absent.uuidString, revision: version))
            #expect(!f.matches.permitsImmichFallback(assetID: fact.assetID.uuidString, revision: version))
            try await f.matches.warmDisplaySources([descriptor(fact.assetID, version)], using: f.manager)
            #expect(f.matches.permitsImmichFallback(assetID: fact.assetID.uuidString, revision: version))
            #expect(!f.matches.hasLocalPhotoIdentity(assetID: fact.assetID, revision: version))
            #expect(f.http.counts == [0, 0, 0, 0, 0] && f.inventory.enumerations == 0)
        }
    }

    @Test func cancelledViewportWarmCannotPublishColdIdentities() async throws {
        try await withDisplayLease(count: 513) { f in
            let value = try #require(f.links.last)
            let descriptor = MediaRequestDescriptor(assetID: value.remoteID.uuidString, updatedAt: .distantPast,
                                                    derivative: .thumbnail, targetPixels: .init(width: 200, height: 200))
            let task = Task { @MainActor in try await f.matches.warmDisplaySources([descriptor], using: f.manager) }
            task.cancel()
            await #expect(throws: CancellationError.self) { try await task.value }
            #expect(f.matches.association(assetID: value.remoteID.uuidString, revision: .distantPast) == nil)
            #expect(f.http.counts == [0, 0, 0, 0, 0])
        }
    }

    @Test func coldKnownIdentityLoadsOfflineWithoutPublishingEveryHotFill() async throws {
        try await withDisplayLease(count: 513) { f in
            let value = try #require(f.links.last), before = f.matches.revision
            #expect(f.matches.association(assetID: value.remoteID.uuidString, revision: .distantPast) == nil)
            let restored = try await f.matches.resolveDisplayAssociation(assetID: value.remoteID.uuidString, revision: .distantFuture, using: f.manager)
            #expect(restored == value && f.matches.revision == before)
            #expect(f.http.counts == [0, 0, 0, 0, 0] && f.inventory.enumerations == 0)
        }
    }

    @Test func heldProofSurvivesActualLRUEvictionAndStillPassesDurableVerification() async throws {
        try await withDisplayLease(count: 513) { f in
            let first = try #require(f.links.first), last = try #require(f.links.last)
            #expect(f.matches.association(assetID: first.remoteID.uuidString, revision: .distantPast) == first)
            let lease = try f.matches.beginDisplayRead(association: first, using: f.manager)
            _ = try await f.matches.resolveDisplayAssociation(assetID: last.remoteID.uuidString, revision: .distantFuture, using: f.manager)
            #expect(f.matches.association(assetID: first.remoteID.uuidString, revision: .distantPast) == nil)
            #expect(f.matches.isDisplayReadCurrent(lease))
            try await f.matches.verifyDisplayRead(lease)
            #expect(f.matches.isDisplayReadCurrent(lease) && f.http.counts == [0, 0, 0, 0, 0])
        }
    }

    @Test(arguments: [false, true])
    func finalReadRejectsRemovedOrReplacedProofEvenWhileOldHotEntryRemains(_ replaced: Bool) async throws {
        try await withDisplayLease(count: 1) { f in
            let first = try #require(f.links.first), lease = try f.matches.beginDisplayRead(association: first, using: f.manager)
            if replaced {
                let replacement = LocalMediaAssociation(remoteID: first.remoteID, remoteRevision: first.remoteRevision,
                                                        localIdentity: .init(localIdentifier: "synthetic-replacement", modificationDate: Date(timeIntervalSince1970: 101), mediaKind: .image),
                                                        checksum: first.checksum, source: .exactCloudIdentity)
                _ = try await f.store.mergeLink(replacement, scope: f.scope, access: .full, permit: LocalMediaSavePermit())
            } else {
                _ = try await f.store.removeLink(first.remoteID, scope: f.scope, permit: LocalMediaSavePermit())
            }
            #expect(f.matches.association(assetID: first.remoteID.uuidString, revision: .distantPast) == first)
            #expect(f.matches.isDisplayReadCurrent(lease))
            await #expect(throws: LocalPhotoDisplayEvidencePending.photoSourceNotConfirmed) { try await f.matches.verifyDisplayRead(lease) }
        }
    }

    @Test(arguments: ["disabled", "permission", "account", "cancelled"])
    func leaseNeverOutlivesConsentPermissionAccountOrTask(_ reason: String) async throws {
        try await withDisplayLease(count: 1) { f in
            let first = try #require(f.links.first), lease = try f.matches.beginDisplayRead(association: first, using: f.manager)
            if reason == "cancelled" {
                let check = Task { @MainActor in
                    guard !f.matches.isDisplayReadCurrent(lease) else { return false }
                    do { try await f.matches.verifyDisplayRead(lease); return false }
                    catch is CancellationError { return true }
                    catch { return false }
                }
                check.cancel()
                let rejected = await check.value
                #expect(rejected)
                return
            }
            if reason == "disabled" {
                await f.matches.setEnabled(false, using: f.manager, followBackup: true)?.value
            }
            if reason == "permission" {
                f.inventory.authorization = .denied
            }
            if reason == "account" {
                f.manager.configure(session: displayLeaseAccount(endpoint: f.endpoint), endpoint: nil)
            }
            #expect(!f.matches.isDisplayReadCurrent(lease))
            await #expect(throws: (any Error).self) { try await f.matches.verifyDisplayRead(lease) }
        }
    }

    @Test(arguments: ["empty", "shared-owner"])
    func emptyIdentityDeclarationsCanBindCallerRevisionDespiteFreshServerTimestamp(_ mode: String) async throws {
        try await withDisplayLease(count: 0, online: true, mode: mode) { f in
            let requested = Date(timeIntervalSince1970: 100)
            let result = try await f.matches.resolveDisplayAssociation(assetID: displayLeaseServerOnlyID.uuidString, revision: requested, using: f.manager)
            #expect(result == nil && f.matches.permitsImmichFallback(assetID: displayLeaseServerOnlyID.uuidString, revision: requested))
            #expect(!f.matches.hasLocalPhotoIdentity(assetID: displayLeaseServerOnlyID, revision: requested))
            let backupEvidence = try await f.matches.backupDisplayAliasEvidence(localIDs: ["synthetic-server-only"], scope: f.scope)
            let progress = try await f.store.progress(scope: f.scope)
            #expect(backupEvidence.isEmpty && progress.matchedLocal == 0 && progress.associationCount == 0)
            #expect(!f.matches.permitsImmichFallback(assetID: displayLeaseServerOnlyID.uuidString, revision: Date(timeIntervalSince1970: 200)))
            let facts = try await f.store.lookupSourceFacts(assetIDs: [displayLeaseServerOnlyID], scope: f.scope, access: .full)
            #expect(facts.count == 1 && facts.first?.displayRevision == requested)
            let before = f.http.counts
            f.manager.configure(session: f.account, endpoint: nil)
            let coldStore = LocalPhotoDisplayReconciliationStore(directory: f.displayDirectory)
            let cold = f.makeController(store: coldStore)
            await cold.restoreAndRefresh(using: f.manager, scope: f.scope)?.value
            let restored = try await cold.resolveDisplayAssociation(assetID: displayLeaseServerOnlyID.uuidString, revision: requested, using: f.manager)
            #expect(restored == nil && cold.permitsImmichFallback(assetID: displayLeaseServerOnlyID.uuidString, revision: requested))
            #expect(f.http.counts == before)
        }
    }

    @Test(arguments: ["bad-marker", "bad-mobile", "bad-envelope", "malformed-owner", "forbidden"])
    func malformedDeclarationsOrDeniedAssetReadNeverGrantImmichFallback(_ mode: String) async throws {
        try await withDisplayLease(count: 0, online: true, mode: mode) { f in
            let requested = Date(timeIntervalSince1970: 100)
            do { _ = try await f.matches.resolveDisplayAssociation(assetID: displayLeaseServerOnlyID.uuidString, revision: requested, using: f.manager) }
            catch { /* An explicit pending error is also a refusal, never a negative capability. */ }
            #expect(!f.matches.permitsImmichFallback(assetID: displayLeaseServerOnlyID.uuidString, revision: requested))
            let facts = try await f.store.lookupSourceFacts(assetIDs: [displayLeaseServerOnlyID], scope: f.scope, access: .full)
            #expect(facts.isEmpty && f.http.counts[4] == 0)
        }
    }
}

private nonisolated let displayLeaseServerOnlyID = UUID(uuidString: "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee")!
private nonisolated let displayLeaseChecksum = Data(repeating: 1, count: 20).base64EncodedString()

@MainActor private func withDisplayLease(count: Int, online: Bool = false, mode: String = "empty",
                                         _ body: @MainActor (DisplayLeaseFixture) async throws -> Void) async throws
{
    let f = try await DisplayLeaseFixture(count: count, online: online, mode: mode)
    do { try await body(f); await f.close() }
    catch { await f.close(); throw error }
}

@MainActor private final class DisplayLeaseInventory: LocalPhotoInventoryReading {
    var authorization = LocalPhotoLibraryAccess.full
    private(set) var enumerations = 0
    func requestAuthorization() async -> LocalPhotoLibraryAccess {
        authorization
    }

    func localIdentifiers(validateContext: @MainActor () throws -> Void) async throws -> [String] {
        try Task.checkCancellation(); try validateContext(); enumerations += 1; return []
    }
}

@MainActor private struct DisplayLeaseNoMetadata: LocalPhotoMetadataReading {
    func snapshots(for ids: [String], validateContext: @MainActor () throws -> Void) async throws -> [LocalPhotoSnapshot] {
        try Task.checkCancellation(); try validateContext()
        #expect(ids.isEmpty)
        return []
    }
}

@MainActor private struct DisplayLeaseNoChecksum: LocalPhotoChecksumReading {
    func checksum(for _: LocalPhotoSnapshot, validateContext _: @MainActor () throws -> Void) async throws -> LocalPhotoChecksumOutcome {
        Issue.record("Display identity reads must not read original bytes"); throw LibraryWriteError.unavailable
    }
}

@MainActor private final class DisplayLeaseFixture {
    let root: URL
    let displayDirectory: URL
    let endpoint: URL
    let account: AccountSession
    let scope: MediaAccountScope
    let manager: LibraryManagementController
    let store: LocalPhotoDisplayReconciliationStore
    let matches: LocalMediaMatchController
    let inventory: DisplayLeaseInventory
    let http: DisplayLeaseHTTP
    let links: [LocalMediaAssociation]
    private var controllers: [LocalMediaMatchController]

    init(count: Int, online: Bool, mode: String) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "DisplayReadLease-" + UUID().uuidString, directoryHint: .isDirectory)
        self.root = root
        let displayDirectory = root.appending(path: "display", directoryHint: .isDirectory)
        self.displayDirectory = displayDirectory
        let endpoint = URL(string: "https://display-lease-" + UUID().uuidString.lowercased() + ".invalid/api")!
        self.endpoint = endpoint
        let account = displayLeaseAccount(endpoint: endpoint), scope = MediaAccountScope(session: account)
        self.account = account; self.scope = scope
        let store = LocalPhotoDisplayReconciliationStore(directory: displayDirectory), inventory = DisplayLeaseInventory()
        self.store = store; self.inventory = inventory
        let http = DisplayLeaseHTTP(ownerID: account.userID, mode: mode)
        self.http = http
        DisplayLeaseProtocol.install(http, host: endpoint.host!)
        let manager = LibraryManagementController(configurationFactory: {
            let configuration = URLSessionConfiguration.ephemeral; configuration.protocolClasses = [DisplayLeaseProtocol.self]; return configuration
        })
        self.manager = manager
        let matches = Self.controller(store: store, inventory: inventory, settings: root.appending(path: "settings"))
        self.matches = matches; controllers = [matches]
        var seeded: [LocalMediaAssociation] = []
        for index in 0 ..< count {
            let remote = UUID(uuidString: "00000000-0000-4000-8000-" + String(format: "%012d", index + 1))!
            seeded.append(.init(remoteID: remote, remoteRevision: Date(timeIntervalSince1970: 200),
                                localIdentity: .init(localIdentifier: "lease-local-" + String(index), modificationDate: Date(timeIntervalSince1970: 100), mediaKind: .image),
                                checksum: displayLeaseChecksum, source: .exactCloudIdentity))
        }
        links = seeded
        try await seedDisplayLeaseStore(store, links: seeded, scope: scope)
        manager.configure(session: account, endpoint: online ? endpoint : nil)
        await matches.restoreAndRefresh(using: manager, scope: scope)?.value
        #expect(matches.enabled && matches.sourcePolicyReady)
    }

    private static func controller(store: LocalPhotoDisplayReconciliationStore, inventory: DisplayLeaseInventory, settings: URL) -> LocalMediaMatchController {
        .init(inventory: inventory, metadata: DisplayLeaseNoMetadata(), checksum: DisplayLeaseNoChecksum(),
              persistence: LocalMediaAssociationStore(directory: settings), displayPersistence: LocalPhotoDisplayAssociationStore(reconciliationStore: store),
              observeChanges: false, strictPhotoSourcePolicy: true, reconciliationStore: store, reconciliationDiagnosticsURL: nil)
    }

    func makeController(store: LocalPhotoDisplayReconciliationStore) -> LocalMediaMatchController {
        let value = Self.controller(store: store, inventory: inventory, settings: root.appending(path: "settings"))
        controllers.append(value); return value
    }

    func close() async {
        for value in controllers {
            value.suspendFullLibraryMatching(); await value.fullLibraryReconciler?.waitForRetirement()
        }
        manager.configure(session: nil, endpoint: nil)
        DisplayLeaseProtocol.remove(host: endpoint.host!)
        // Controller/facade actors and just-finished tasks may still own SQLite connections.
        // Keep this synthetic random temporary directory for test-host/OS cleanup; never unlink an open database.
    }
}

private nonisolated func displayLeaseAccount(endpoint: URL) -> AccountSession {
    .init(apiURL: endpoint, accessToken: "display-lease-fixture", userID: UUID().uuidString.lowercased(), userEmail: "synthetic@example.invalid", name: "Synthetic", isAdmin: false,
          serverVersion: .init(major: 3, minor: 4, patch: 2, prerelease: nil))
}

private nonisolated func seedDisplayLeaseStore(_ store: LocalPhotoDisplayReconciliationStore, links: [LocalMediaAssociation], scope: MediaAccountScope) async throws {
    let permit = LocalMediaSavePermit(), id = try await store.beginMetadataReplay(scope: scope, permit: permit)
    let events = try links.enumerated().map { index, link in
        try LocalPhotoDisplayIdentityEvent.upsert(assetID: link.remoteID, key: "mobile-app",
                                                  value: JSONSerialization.data(withJSONObject: ["iCloudId": "lease-cloud-" + String(index), "createdAt": "1970-01-01T00:01:40Z"]),
                                                  ack: "AssetMetadataV1|" + UUID().uuidString)
    }
    for start in stride(from: 0, to: events.count, by: 64) {
        _ = try await store.stageMetadata(Array(events[start ..< min(start + 64, events.count)]), snapshotID: id, scope: scope, permit: permit)
    }
    let snapshot = try await store.completeMetadataSnapshot(snapshotID: id,
                                                            receipt: .init(completeAck: "SyncCompleteV1|" + UUID().uuidString, rawRowCount: events.count + 1,
                                                                           recognizedEventCount: events.count, ignoredMetadataEventCount: 0, batchCount: (events.count + 63) / 64), scope: scope, permit: permit)
    let generation = UUID()
    if links.isEmpty {
        _ = try await store.commitBatch([], links: [], checkpoint: .init(snapshotID: id, evidenceVersion: snapshot.evidenceVersion,
                                                                         inventoryFingerprint: "synthetic-read-lease", access: .full, photosGeneration: generation, totalLocal: 0, processedLocal: 0, completed: true), scope: scope, permit: permit)
    }
    for start in stride(from: 0, to: links.count, by: 64) {
        let last = min(start + 64, links.count), batch = Array(links[start ..< last])
        let rows = batch.enumerated().map { offset, link in
            LocalPhotoDisplayLocalWork(localID: link.localIdentity.localIdentifier, cloudID: "lease-cloud-" + String(start + offset),
                                       identityVersion: "synthetic-current", evidenceHash: "synthetic-evidence", result: .matched, reason: .matched)
        }
        _ = try await store.commitBatch(rows, links: batch, checkpoint: .init(snapshotID: id, evidenceVersion: snapshot.evidenceVersion,
                                                                              inventoryFingerprint: "synthetic-read-lease", access: .full, photosGeneration: generation, totalLocal: links.count, processedLocal: last,
                                                                              completed: last == links.count), scope: scope, permit: permit)
    }
}

/// Only fixed identity/metadata reads are allowed; media paths and writes have no fallback transport.
private final nonisolated class DisplayLeaseHTTP: Sendable {
    let ownerID: String
    let mode: String
    private let requests = Mutex([0, 0, 0, 0, 0])
    var counts: [Int] {
        requests.withLock { $0 }
    }

    init(ownerID: String, mode: String) {
        self.ownerID = ownerID; self.mode = mode
    }

    func reply(_ request: URLRequest) throws -> (Int, String, Data) {
        guard request.value(forHTTPHeaderField: "Authorization") == "Bearer display-lease-fixture", let path = request.url?.path else { throw URLError(.userAuthenticationRequired) }
        if request.httpMethod == "GET", path == "/api/sync/ack" {
            requests.withLock { $0[0] += 1 }; return (200, "application/json", Data("[]".utf8))
        }
        if request.httpMethod == "POST", path == "/api/sync/stream" {
            requests.withLock { $0[1] += 1 }
            return (200, "application/jsonlines+json", Data((#"{"type":"SyncCompleteV1","data":{},"ack":"SyncCompleteV1|11111111-1111-4111-8111-111111111111"}"# + "\n").utf8))
        }
        let assetPath = "/api/assets/" + displayLeaseServerOnlyID.uuidString.lowercased()
        if request.httpMethod == "GET", path == assetPath {
            requests.withLock { $0[2] += 1 }
            if mode == "forbidden" {
                return (403, "application/json", Data(#"{"message":"Forbidden"}"#.utf8))
            }
            let returnedOwner = mode == "malformed-owner" ? "invalid-owner" : mode == "shared-owner" ? UUID().uuidString : ownerID
            let value: [String: Any] = ["id": displayLeaseServerOnlyID.uuidString, "ownerId": returnedOwner,
                                        "type": "IMAGE", "isTrashed": false, "isOffline": false, "isEdited": false, "checksum": displayLeaseChecksum,
                                        "createdAt": "1970-01-01T00:03:20Z", "fileCreatedAt": "1970-01-01T00:03:20Z", "updatedAt": "1970-01-01T00:05:00Z"]
            return try (200, "application/json", JSONSerialization.data(withJSONObject: value))
        }
        if request.httpMethod == "GET", path == assetPath + "/metadata" {
            requests.withLock { $0[3] += 1 }
            let body = switch mode {
            case "bad-marker": #"[{"key":"remmich-icloud-match","value":{"invalid":true}}]"#
            case "bad-mobile": #"[{"key":"mobile-app","value":"invalid"}]"#
            case "bad-envelope": #"{"unexpected":"not-an-array"}"#
            default: "[]"
            }
            return (200, "application/json", Data(body.utf8))
        }
        requests.withLock { $0[4] += 1 }; throw URLError(.unsupportedURL)
    }
}

private final nonisolated class DisplayLeaseProtocol: URLProtocol, @unchecked Sendable {
    private static let servers = Mutex<[String: DisplayLeaseHTTP]>([:])
    private let stopped = Mutex(false)
    static func install(_ server: DisplayLeaseHTTP, host: String) {
        servers.withLock { $0[host] = server }
    }

    static func remove(host: String) {
        _ = servers.withLock { $0.removeValue(forKey: host) }
    }

    override class func canInit(with _: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        do {
            guard let url = request.url, let server = Self.servers.withLock({ $0[url.host ?? ""] }) else { throw URLError(.unsupportedURL) }
            let (status, mime, data) = try server.reply(request)
            guard !stopped.withLock({ $0 }), let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": mime]) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
        } catch {
            if !stopped.withLock({ $0 }) {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {
        stopped.withLock { $0 = true }
    }
}
