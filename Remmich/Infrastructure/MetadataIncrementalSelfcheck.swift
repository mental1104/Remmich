#if DEBUG
    import Foundation
    import SQLite3
    import Synchronization

    /// 显式Debug自检：生产HTTP客户端/协调器/SQLite均保留，只替换网络来源并使用独立临时数据库。
    enum MetadataIncrementalSelfcheck {
        struct Failure: Error {
            let checks: [String: Bool]
            let domain: String
            let code: Int
        }

        @MainActor static func run() async throws -> [String: Bool] {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("metadata-check-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let account = AccountSession(apiURL: URL(string: "https://metadata-fixture.invalid/api")!, accessToken: "fixture-token",
                                         userID: UUID().uuidString, userEmail: "fixture@example.invalid", name: "Fixture", isAdmin: false,
                                         serverVersion: .init(major: 3, minor: 4, patch: 2, prerelease: nil))
            let scope = MediaAccountScope(session: account)
            let store = LocalPhotoDisplayReconciliationStore(directory: folder)
            let cold = LocalPhotoDisplayReconciliationStore(directory: folder)
            MetadataFixtureProtocol.reset(path: folder.appendingPathComponent(scope.cacheNamespace + ".sqlite").path)
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [MetadataFixtureProtocol.self]
            let client = LibraryMutationClient(apiURL: account.apiURL, token: account.accessToken, userID: account.userID,
                                               configuration: config, identitySyncScope: scope, metadataIncrementalEnabled: true,
                                               identitySyncDirectory: folder)
            defer { client.cancel() }
            var checks: [String: Bool] = [:]
            do {
                let first = try await client.readPhotoDisplaySnapshot(store: store, scope: scope, permit: LocalMediaSavePermit(), onProgress: { _, _ in })
                checks["fullBaselineAccepted"] = first.receipt.recognizedEventCount == 2 && first.acceptedEventCount == 4
                checks["unknownKeyAckRetained"] = first.receipt.entityAcks?.contains("AssetMetadataV1|u2") == true
                checks["completionAckPersisted"] = try await store.metadataSyncCursor(scope: scope)?.appliedAcks.contains(first.receipt.completeAck) == true
                MetadataFixtureProtocol.next(.delta)
                let second = try await client.readPhotoDisplaySnapshot(store: store, scope: scope, permit: LocalMediaSavePermit(), onProgress: { _, _ in })
                let values = try await client.localMediaMetadataSnapshot()
                let identities = try values.map { try JSONDecoder().decode(LocalMediaMobileMetadata.self, from: $0.value).cloudId }
                checks["deltaUpdatesAndDeletes"] = Set(identities) == ["fixture-b2", "fixture-c"] && values.count == 2
                checks["legacyBackupReadsFullDictionary"] = values.count == 2 && second.acceptedEventCount == 7
                checks["emptyDeltaKeepsAcceptedCount"] = try await store.metadataSnapshot(scope: scope)?.acceptedEventCount == 7
                MetadataFixtureProtocol.next(.truncated)
                let stable = try await store.metadataSnapshot(scope: scope)
                do {
                    _ = try await client.readPhotoDisplaySnapshot(store: store, scope: scope, permit: LocalMediaSavePermit(), onProgress: { _, _ in })
                    checks["truncatedStreamRejected"] = false
                } catch LocalPhotoDisplayIdentityStreamError.incomplete { checks["truncatedStreamRejected"] = true }
                checks["truncationPreservesActiveDictionary"] = try await store.metadataSnapshot(scope: scope) == stable
                MetadataFixtureProtocol.next(.appendWithLostAck)
                let pending = try await client.readPhotoDisplaySnapshot(store: store, scope: scope, permit: LocalMediaSavePermit(), onProgress: { _, _ in })
                checks["lostAckDeferred"] = pending.pendingServerAcknowledgement
                let committed = try await store.metadataSnapshot(scope: scope)
                checks["commitPrecedesAck"] = committed?.acceptedEventCount == 8 && MetadataFixtureProtocol.statistics().durabilityViolations == 0
                // 使用新连接模拟冷恢复；待确认ACK必须先补发，不能重新清空或重复累加已接受事件。
                _ = try await client.readPhotoDisplaySnapshot(store: cold, scope: scope, permit: LocalMediaSavePermit(), onProgress: { _, _ in })
                let recovered = try await cold.metadataSnapshot(scope: scope)
                let recoveredValues = try await client.localMediaMetadataSnapshot()
                checks["coldPendingAckRecovered"] = recovered?.acceptedEventCount == 8 && recoveredValues.count == 3
                let protected = try await cold.metadataSnapshot(scope: scope)
                MetadataFixtureProtocol.injectForeignAck()
                do {
                    _ = try await client.readPhotoDisplaySnapshot(store: cold, scope: scope, permit: LocalMediaSavePermit(), onProgress: { _, _ in })
                    checks["foreignCheckpointRejected"] = false
                } catch LocalPhotoDisplayIdentityStreamError.metadataCheckpointExists { checks["foreignCheckpointRejected"] = true }
                checks["foreignCheckpointPreservesDictionary"] = try await cold.metadataSnapshot(scope: scope) == protected
                let stats = MetadataFixtureProtocol.statistics()
                checks["oneFullTransferOnly"] = stats.fullStreams == 1
                checks["noResetOrOtherEntityAck"] = stats.forbiddenRequests == 0
                client.cancel()
                do { try client.requireMetadataSyncCurrent(); checks["cancelledClientRejected"] = false }
                catch is CancellationError { checks["cancelledClientRejected"] = true }
                await store.close(); await cold.close()
                return checks
            } catch {
                await store.close(); await cold.close()
                throw Failure(checks: checks, domain: (error as NSError).domain, code: (error as NSError).code)
            }
        }
    }

    /// 只响应专用.invalid测试域，不拦截App任何真实请求；数据均为合成元数据，ACK前独立读盘验证提交。
    private final nonisolated class MetadataFixtureProtocol: URLProtocol, @unchecked Sendable {
        enum Step { case empty, delta, truncated, appendWithLostAck }
        struct Statistics { let fullStreams: Int; let durabilityViolations: Int; let forbiddenRequests: Int }
        private struct State {
            var path = ""
            var acks: [String: String] = [:]
            var next = Step.empty
            var fullStreams = 0
            var durabilityViolations = 0
            var forbiddenRequests = 0
            var loseAck = false
            var expectedRows = 2
        }

        private static let state = Mutex(State())
        private static let a = UUID(uuidString: "10000000-0000-4000-8000-000000000001")!
        private static let b = UUID(uuidString: "10000000-0000-4000-8000-000000000002")!
        private static let c = UUID(uuidString: "10000000-0000-4000-8000-000000000003")!
        private static let e = UUID(uuidString: "10000000-0000-4000-8000-000000000004")!

        static func reset(path: String) {
            state.withLock { $0 = State(path: path) }
        }

        static func next(_ value: Step) {
            state.withLock { $0.next = value }
        }

        static func injectForeignAck() {
            state.withLock { $0.acks["AssetMetadataV1"] = "AssetMetadataV1|foreign" }
        }

        static func statistics() -> Statistics {
            state.withLock { .init(fullStreams: $0.fullStreams, durabilityViolations: $0.durabilityViolations, forbiddenRequests: $0.forbiddenRequests) }
        }

        override class func canInit(with request: URLRequest) -> Bool {
            request.url?.host == "metadata-fixture.invalid"
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func stopLoading() {}

        override func startLoading() {
            let reply: (Int, String, Data) = Self.state.withLock { value in
                do {
                    let path = request.url?.path ?? ""
                    if request.httpMethod == "GET", path == "/api/sync/ack" {
                        let acks = value.acks.map { ["type": $0.key, "ack": $0.value] }
                        return try (200, "application/json", JSONSerialization.data(withJSONObject: acks))
                    }
                    if request.httpMethod == "POST", path == "/api/sync/ack" {
                        if Self.durableRows(value.path) != value.expectedRows {
                            value.durabilityViolations += 1; return (500, "application/json", Data())
                        }
                        if value.loseAck {
                            value.loseAck = false; return (503, "application/json", Data())
                        }
                        var data = request.httpBody
                        if data == nil, let stream = request.httpBodyStream {
                            stream.open(); defer { stream.close() }
                            var buffer = [UInt8](repeating: 0, count: 4096); var collected = Data()
                            while stream.hasBytesAvailable {
                                let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 {
                                    break
                                }; collected.append(contentsOf: buffer.prefix(n))
                            }
                            data = collected
                        }
                        guard let data, let body = try JSONSerialization.jsonObject(with: data) as? [String: [String]], let acks = body["acks"] else { return (400, "application/json", Data()) }
                        for ack in acks {
                            let type = ack.components(separatedBy: "|")[0]
                            guard ["AssetMetadataV1", "AssetMetadataDeleteV1", "SyncCompleteV1"].contains(type) else { value.forbiddenRequests += 1; return (400, "application/json", Data()) }
                            value.acks[type] = ack
                        }
                        return (204, "application/json", Data())
                    }
                    if request.httpMethod == "POST", path == "/api/sync/stream" {
                        var frames: [[String: Any]] = []
                        if value.acks.isEmpty {
                            value.fullStreams += 1
                            frames = try [Self.upsert(Self.a, "fixture-a", "u0"), Self.upsert(Self.b, "fixture-b", "u1"),
                                          ["type": "AssetMetadataV1", "ack": "AssetMetadataV1|u2", "data": ["assetId": Self.b.uuidString, "key": "unrelated", "value": ["value": "synthetic"]]]]
                        } else {
                            switch value.next {
                            case .empty: break
                            case .delta:
                                frames = try [["type": "AssetMetadataDeleteV1", "ack": "AssetMetadataDeleteV1|d1", "data": ["assetId": Self.a.uuidString, "key": "mobile-app"]],
                                              Self.upsert(Self.b, "fixture-b2", "u3"), Self.upsert(Self.c, "fixture-c", "u4")]
                            case .truncated: frames = try [Self.upsert(Self.e, "fixture-e", "u5")]
                            case .appendWithLostAck:
                                frames = try [Self.upsert(Self.e, "fixture-e", "u5")]; value.loseAck = true; value.expectedRows = 3
                            }
                        }
                        let truncated = value.next == .truncated
                        value.next = .empty
                        if !truncated {
                            frames.append(["type": "SyncCompleteV1", "ack": "SyncCompleteV1|" + UUID().uuidString, "data": [:]])
                        }
                        let lines = try frames.map { try JSONSerialization.data(withJSONObject: $0) + Data([10]) }
                        return (200, "application/jsonlines+json", lines.reduce(into: Data()) { $0.append($1) })
                    }
                    value.forbiddenRequests += 1
                    return (500, "application/json", Data())
                } catch { return (500, "application/json", Data()) }
            }
            guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: reply.0, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": reply.1]) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.2)
            client?.urlProtocolDidFinishLoading(self)
        }

        private static func upsert(_ id: UUID, _ cloud: String, _ ack: String) throws -> [String: Any] {
            let metadata = try LocalMediaMobileMetadata(cloudId: cloud, createdAt: nil, adjustmentTime: nil, latitude: nil, longitude: nil)
            let value = try JSONSerialization.jsonObject(with: JSONEncoder().encode(metadata))
            return ["type": "AssetMetadataV1", "ack": "AssetMetadataV1|" + ack, "data": ["assetId": id.uuidString, "key": "mobile-app", "value": value]]
        }

        private static func durableRows(_ path: String) -> Int {
            var db: OpaquePointer?
            guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return -1 }
            defer { sqlite3_close(db) }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT count(*) FROM metadata_rows WHERE snapshot_id=(SELECT value FROM meta WHERE key='active')", -1, &stmt, nil) == SQLITE_OK else { return -1 }
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_step(stmt) == SQLITE_ROW else { return -1 }
            return Int(sqlite3_column_int64(stmt, 0))
        }
    }
#endif
