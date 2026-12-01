#if DEBUG
    import AVFoundation
    import CryptoKit
    import Foundation
    import Synchronization

    /// Synthetic bytes and account only. Exercises the production parser, SQLite receipt transaction
    /// and backup worker; never writes Photos, calls the real server or changes user backup consent.
    enum DownloadOriginSelfcheck {
        @MainActor static func run() async throws -> [String: Bool] {
            var checks: [String: Bool] = [:]
            checks["photosMenuOnlyOffersOriginals"] = [(false, false), (true, false), (false, true)].allSatisfy {
                MediaExportTier.choices(video: $0.0, live: $0.1) == [.original]
            }
            checks["previewCacheChoicesRemainAvailable"] = MediaExportTier.cachedRepresentationChoices(video: false, live: false) == [.thumbnail, .preview, .full, .original]
            var legacyJobs: [MediaExportJob] = []
            let derivativeStages: [MediaExportStage] = [.queued, .preparing, .downloading, .waiting, .paused, .awaitingPhotos, .saving, .uncertain, .completed, .failed, .cancelled]
            for tier in MediaExportTier.allCases {
                for stage in derivativeStages {
                    var value = MediaExportJob(id: UUID(), assetID: UUID().uuidString, revision: .distantPast, capturedAt: .distantPast,
                                               localOffsetHours: 0, video: tier == .playback, motionID: nil, tier: tier,
                                               metadata: .init(assetID: "synthetic", detail: nil))
                    value.stage = stage
                    legacyJobs.append(value)
                }
            }
            let receipt = MediaPhotosReceipt(key: "legacy-preview", assetID: "synthetic", revision: .distantPast,
                                             tier: .preview, photosID: "synthetic", albumID: "synthetic", savedAt: .distantPast)
            var legacy = MediaExportJournal(jobs: legacyJobs, receipts: [receipt], albumID: "synthetic")
            legacy.retireDerivativeSaves(reason: "originals only")
            checks["legacyDerivativeWorkCannotRestart"] = zip(legacyJobs, legacy.jobs).allSatisfy { before, after in
                if before.tier == .original {
                    return before.stage == after.stage
                }
                switch before.stage {
                case .queued, .preparing, .downloading, .waiting, .paused, .awaitingPhotos: return after.stage == .cancelled && !after.canRetry
                case .saving: return after.stage == .uncertain && !after.canRetry
                default: return before.stage == after.stage && !after.canRetry
                }
            }
            checks["legacySavedCopiesAndReceiptsPreserved"] = legacy.receipts.map(\.photosID) == [receipt.photosID]
                && legacy.jobs.count == legacyJobs.count && legacy.jobs.filter { $0.stage == .completed }.count == MediaExportTier.allCases.count
            let once = try JSONEncoder().encode(legacy)
            legacy.retireDerivativeSaves(reason: "originals only")
            checks["legacyRetirementIsIdempotent"] = try JSONDecoder().decode(MediaExportJournal.self, from: once).jobs.map(\.stage) == legacy.jobs.map(\.stage)
            for tier in MediaExportTier.allCases where !tier.canSaveToPhotos {
                let job = legacyJobs.first { $0.tier == tier }!
                do {
                    _ = try await MediaPhotosWriter().save(job: job, file: URL(fileURLWithPath: "/nonexistent-synthetic"), motion: nil, albumID: "synthetic")
                    checks["writerRejectsDerivative.\(tier.rawValue)"] = false
                } catch MediaExportFailure.originalsOnly { checks["writerRejectsDerivative.\(tier.rawValue)"] = true }
                catch { checks["writerRejectsDerivative.\(tier.rawValue)"] = false }
            }
            do {
                let root = FileManager.default.temporaryDirectory.appendingPathComponent("download-origin-check-" + UUID().uuidString)
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: root) }
                let owner = UUID(), asset = UUID(), now = Date(timeIntervalSince1970: 100)
                let account = AccountSession(apiURL: URL(string: "https://download-fixture.invalid/api")!, accessToken: "synthetic",
                                             userID: owner.uuidString, userEmail: "fixture@example.invalid", name: "Fixture", isAdmin: false,
                                             serverVersion: .init(major: 3, minor: 4, patch: 2, prerelease: nil))
                let scope = MediaAccountScope(session: account)
                let svg = root.appendingPathComponent("synthetic.svg")
                try Data(#"<svg xmlns="http://www.w3.org/2000/svg" width="10" height="10"><rect width="10" height="10"/></svg>"#.utf8).write(to: svg)
                let svgJob = MediaExportJob(id: UUID(), assetID: asset.uuidString, revision: now, capturedAt: now, localOffsetHours: 0,
                                            video: false, motionID: nil, tier: .original, metadata: .init(assetID: "synthetic", detail: nil))
                do {
                    _ = try await MediaExportFiles().prepareImage(svg, job: svgJob)
                    checks["svgOriginalNeverBecomesPreviewInstance"] = false
                } catch let MediaExportFailure.message(message) {
                    checks["svgOriginalNeverBecomesPreviewInstance"] = try message == "SVG originals cannot be saved to Photos. Share the original file to Files instead."
                        && (FileManager.default.contentsOfDirectory(atPath: root.path)) == ["synthetic.svg"]
                } catch { checks["svgOriginalNeverBecomesPreviewInstance"] = false }
                let bytes = Data("a synthetic preview, deliberately different from original".utf8)
                let digest = Data(Insecure.SHA1.hash(data: bytes)).base64EncodedString()
                let original = Data(Insecure.SHA1.hash(data: Data("synthetic original".utf8))).base64EncodedString()
                var first = MediaDownloadOrigin(version: 1, importID: UUID(), assetID: asset, ownerID: owner, remoteRevision: now,
                                                serverChecksum: original, representationChecksum: digest, motionChecksum: nil,
                                                tier: .preview, video: false, metadata: nil)
                let base = first
                var second = MediaDownloadOrigin(version: 1, importID: UUID(), assetID: asset, ownerID: owner, remoteRevision: now,
                                                 serverChecksum: original, representationChecksum: digest, motionChecksum: nil,
                                                 tier: .preview, video: false, metadata: nil)
                let cloudA = try JSONDecoder().decode(LocalMediaMobileMetadata.self, from: Data(#"{"iCloudId":"synthetic-cloud-A","createdAt":null,"adjustmentTime":null,"latitude":null,"longitude":null}"#.utf8))
                let cloudB = try JSONDecoder().decode(LocalMediaMobileMetadata.self, from: Data(#"{"iCloudId":"synthetic-cloud-B","createdAt":null,"adjustmentTime":null,"latitude":null,"longitude":null}"#.utf8))
                first.metadata = cloudA; second.metadata = cloudB
                try first.validate(); try second.validate()
                checks["concurrentImportsHaveIndependentKeys"] = Set([base.key, first.key, second.key]).count == 3
                checks["filenameIsOnlyImportHint"] = MediaDownloadOrigin.importID(in: base.filenamePrefix + "primary.jpg") == base.importID && MediaDownloadOrigin.assetID(in: base.filenamePrefix + "primary.jpg") == asset
                let badOriginal = MediaDownloadOrigin(version: 1, importID: UUID(), assetID: asset, ownerID: owner, remoteRevision: now,
                                                      serverChecksum: original, representationChecksum: digest, motionChecksum: nil,
                                                      tier: .original, video: false, metadata: nil)
                do { try badOriginal.validate(); checks["previewCannotClaimOriginalBytes"] = false }
                catch { checks["previewCannotClaimOriginalBytes"] = true }
                var parser = try LocalMediaMetadataStreamDecoder(cloudIDs: nil)
                try parser.appendPersisted([base, first, second].map { try .init(assetID: asset, key: $0.key, value: JSONEncoder().encode($0)) })
                let candidates = try parser.finishPersisted()
                checks["twoCloudAliasesRetainedWithoutFalseBaseIdentity"] = try candidates.count == 2 && Set(candidates.map { try JSONDecoder().decode(LocalMediaMobileMetadata.self, from: $0.value).cloudId }) == [cloudA.cloudId, cloudB.cloudId]
                checks["aliasesRemainDownloadedRepresentations"] = candidates.allSatisfy { $0.isDownloadedRepresentation && $0.downloadServerChecksum == original }
                let config = URLSessionConfiguration.ephemeral
                config.protocolClasses = [DownloadOriginProtocol.self]
                DownloadOriginProtocol.reset(origin: base)
                let client = LibraryMutationClient(apiURL: account.apiURL, token: account.accessToken, userID: account.userID, configuration: config)
                defer { client.cancel() }
                try await client.recordDownloadOrigin(base)
                try await client.recordDownloadOrigin(first)
                try await client.recordDownloadOrigin(second)
                checks["serverKeepsBaseAndBothDeviceAliases"] = DownloadOriginProtocol.keys() == Set([base.key, first.key, second.key])
                checks["targetedOriginReadRecoversPreviouslyIgnoredKey"] = try await client.downloadOrigin(assetID: asset, importID: base.importID) == base
                DownloadOriginProtocol.rejectNextWrite()
                do { try await client.recordDownloadOrigin(base); checks["server503DoesNotAcknowledgeSave"] = false }
                catch LibraryWriteError.http(503) { checks["server503DoesNotAcknowledgeSave"] = true }
                client.cancel()
                let beforeCancel = DownloadOriginProtocol.keys()
                do { try await client.recordDownloadOrigin(first); checks["cancelledAccountCannotPublishOrigin"] = false }
                catch is CancellationError { checks["cancelledAccountCannotPublishOrigin"] = DownloadOriginProtocol.keys() == beforeCancel }
                let display = LocalPhotoDisplayReconciliationStore(directory: root.appendingPathComponent("display"))
                let permit = LocalMediaSavePermit()
                let replay = try await display.beginMetadataReplay(scope: scope, permit: permit)
                let staged = try await display.stageMetadata([.upsert(assetID: asset, key: base.key, value: JSONEncoder().encode(base), ack: "AssetMetadataV1|base")], snapshotID: replay, scope: scope, permit: permit)
                let snapshot = try await display.completeMetadataSnapshot(snapshotID: replay,
                                                                          receipt: .init(completeAck: "SyncCompleteV1|" + UUID().uuidString, rawRowCount: 2, recognizedEventCount: 1, ignoredMetadataEventCount: 0, batchCount: 1), scope: scope, permit: permit)
                let restoredOrigins = try await display.downloadOrigins(snapshotID: snapshot.id, scope: scope)
                checks["baseDigestRestoresFromMetadataDictionary"] = staged && restoredOrigins == [base]
                let fact = LocalPhotoDisplaySourceFact(assetID: asset, displayRevision: now, observedAt: now, access: .full)
                checks["preCloudDownloadDoesNotHideImmichThumbnail"] = try await display.saveSourceFact(fact, scope: scope, permit: permit)
                let factCold = LocalPhotoDisplayReconciliationStore(directory: root.appendingPathComponent("display"))
                checks["preCloudServerSourceFactSurvivesColdRead"] = try await factCold.lookupSourceFacts(assetIDs: [asset], scope: scope, access: .full).count == 1
                let aliasReplay = try await display.beginMetadataReplay(scope: scope, permit: permit)
                _ = try await display.stageMetadata([.upsert(assetID: asset, key: first.key, value: JSONEncoder().encode(first), ack: "AssetMetadataV1|alias")], snapshotID: aliasReplay, scope: scope, permit: permit)
                _ = try await display.completeMetadataSnapshot(snapshotID: aliasReplay,
                                                               receipt: .init(completeAck: "SyncCompleteV1|" + UUID().uuidString, rawRowCount: 2, recognizedEventCount: 1, ignoredMetadataEventCount: 0, batchCount: 1), scope: scope, permit: permit)
                checks["publishedCloudAliasRevokesServerOnlyFact"] = try await factCold.lookupSourceFacts(assetIDs: [asset], scope: scope, access: .full).isEmpty
                let store = SQLiteLibraryIndexStore(databaseURL: root.appendingPathComponent("catalog.sqlite"))
                try await store.prepare(scope: scope)
                let job = MediaExportJob(id: base.importID, assetID: asset.uuidString, revision: now, capturedAt: now,
                                         localOffsetHours: 0, video: false, motionID: nil, tier: .preview,
                                         metadata: .init(assetID: asset.uuidString, detail: nil))
                try await store.saveMediaExports(.init(jobs: [job]), scope: scope)
                let receipt = MediaPhotosReceipt(key: job.key, assetID: job.assetID, revision: now, tier: .preview,
                                                 photosID: "synthetic-local-id", albumID: "synthetic-album", savedAt: now)
                let binding = MediaDownloadBinding(origin: base, photosID: receipt.photosID, modifiedAt: now, kind: "image", cloudPublished: false)
                var invalid = binding; invalid.origin = second
                do {
                    try await store.recordMediaReceipt(receipt, jobID: job.id, filename: "preview.jpg", scope: scope, downloadBinding: invalid)
                    checks["mismatchedBindingRejectsReceipt"] = false
                } catch { checks["mismatchedBindingRejectsReceipt"] = true }
                checks["failedReceiptTransactionPreservesQueue"] = try await store.loadMediaExports(scope: scope).receipts.isEmpty
                try await store.recordMediaReceipt(receipt, jobID: job.id, filename: "preview.jpg", scope: scope, downloadBinding: binding)
                // This concrete actor call must resolve to SQLite, not an async protocol default.
                // The Worker exercises a protocol existential separately below.
                try await store.saveDownloadBinding(binding, scope: scope)
                checks["concreteActorBindingWriteUsesSQLite"] = try await store.downloadBindings(scope: scope) == [binding]
                let cold = SQLiteLibraryIndexStore(databaseURL: root.appendingPathComponent("catalog.sqlite"))
                let restored = try await cold.downloadBindings(scope: scope)
                checks["coldBindingAvailableBeforeCloudID"] = restored == [binding] && restored.first?.identity?.localIdentifier == receipt.photosID
                checks["receiptAndBindingCommitTogether"] = try await cold.loadMediaExports(scope: scope).jobs.first?.stage == .completed
                // Real controller + temporary SQLite, with a Photos port that cannot create assets.
                let statusMedia = MediaLibraryController()
                for verified in [true, false] {
                    let statusPhotos = DownloadStatusReadOnlyPhotos(verified: verified)
                    let status = MediaExportController(store: cold, photos: statusPhotos)
                    status.configure(media: statusMedia, scope: scope)
                    for _ in 0 ..< 60 {
                        if status.ready, !verified || status.verifiedReceiptKeys.contains(receipt.key) {
                            break
                        }
                        try await Task.sleep(for: .milliseconds(50))
                    }
                    let item = TimelineAssetSummary(id: job.assetID, ownerID: scope.userID, capturedAt: now, uploadedAt: now,
                                                    localOffsetHours: 0, mediaKind: .image, durationMilliseconds: nil, aspectRatio: 1,
                                                    isFavorite: false, visibility: .timeline, livePhotoVideoID: nil,
                                                    stack: nil, projectionType: nil, thumbhash: nil, thumbnailRevision: now)
                    let before = status.jobs.count
                    let isDownloaded = status.saved(item)
                    status.enqueue(asset: item, tier: .original, expectedNamespace: scope.cacheNamespace)
                    if verified {
                        checks["legacyReceiptCountsAsDownloaded"] = status.ready && isDownloaded
                        checks["originalRequestReusesLegacyReceipt"] = status.jobs.count == before
                    } else {
                        checks["unknownPhotosReceiptDoesNotDuplicate"] = status.ready && !isDownloaded && status.jobs.count == before && status.message != nil
                    }
                    checks["downloadStatusNeverWritesPhotos.\(verified)"] = await statusPhotos.authorizationRequests == 0
                    status.reset()
                }
                let exporter = OriginExporter(root: root, bytes: bytes, filename: base.filenamePrefix + "preview.jpg")
                let remote = OriginRemote(asset: asset, owner: owner, checksum: original)
                for mismatch in [false, true] {
                    let source = PhotoBackupSource(localID: mismatch ? "changed-copy" : "downloaded-copy", modifiedAt: now, kind: .photo)
                    var journal = PhotoBackupJournal(namespace: scope.cacheNamespace)
                    try journal.enqueue([source])
                    try await store.savePhotoBackups(journal, scope: scope)
                    var plan = PhotoBackupPreflightPlan(allowed: [source], existing: [], review: [])
                    plan.downloadOrigins = [second, base]
                    plan.downloadedSources = [source]
                    exporter.changed = mismatch
                    let result = try await PhotoBackupWorker(store: store, exporter: exporter).run(scope: scope, userID: scope.userID, allowCloud: true,
                                                                                                   client: remote, preflight: plan, validateContext: {}, progress: { _, _ in })
                    let persisted = try await cold.loadPhotoBackups(scope: scope).jobs.first { $0.source == source }
                    let uploadCount = await remote.uploads
                    if mismatch {
                        checks["changedDownloadHeldWithoutUpload"] = result.completed == 0 && persisted?.stage != .completed && uploadCount == 0
                    } else {
                        checks["downloadedPreviewSkippedWithoutUpload"] = result.skipped == 1 && result.completed == 0 && persisted?.stage == .existing && uploadCount == 0
                        let updatedBindings = try await cold.downloadBindings(scope: scope)
                        checks["sameBytesKeepTheirOwnImportIdentity"] = updatedBindings.first { $0.origin.importID == base.importID }?.photosID == source.localID
                        checks["noFabricatedOriginalReceipt"] = persisted?.primaryAssetID == nil && persisted?.primaryChecksum == nil && persisted?.rawReceipt == nil
                    }
                }
                try await cold.removeAccount(namespace: scope.cacheNamespace)
                checks["accountRemovalClearsBindings"] = try await store.downloadBindings(scope: scope).isEmpty
                return checks
            } catch {
                throw MetadataIncrementalSelfcheck.Failure(checks: Dictionary(uniqueKeysWithValues: checks.map { ("downloadOrigin." + $0.key, $0.value) }), domain: String(describing: error), code: (error as NSError).code)
            }
        }
    }

    private actor DownloadStatusReadOnlyPhotos: MediaPhotosWriting {
        let verified: Bool
        var authorizationRequests = 0
        init(verified: Bool) {
            self.verified = verified
        }

        func authorize() async throws {
            authorizationRequests += 1; throw CancellationError()
        }

        func album(savedID _: String?) async throws -> String {
            throw CancellationError()
        }

        func validateLivePhoto(still _: URL, motion _: URL) async throws {
            throw CancellationError()
        }

        func save(job _: MediaExportJob, file _: URL, motion _: URL?, albumID _: String) async throws -> MediaPhotosReceipt {
            throw CancellationError()
        }

        func verifiedKeys(_ receipts: [MediaPhotosReceipt]) async -> MediaPhotosVerification {
            .init(verified: verified ? Set(receipts.map(\.key)) : [])
        }

        func localImageData(receipt _: MediaPhotosReceipt) async throws -> Data? {
            nil
        }

        func localVideoAsset(receipt _: MediaPhotosReceipt) async throws -> AVURLAsset? {
            nil
        }
    }

    private final nonisolated class DownloadOriginProtocol: URLProtocol, @unchecked Sendable {
        private struct State: Sendable {
            var origin: MediaDownloadOrigin?
            var keys = Set<String>()
            var rows: [String: Data] = [:]
            var reject = false
        }

        private static let state = Mutex(State())
        static func reset(origin: MediaDownloadOrigin) {
            state.withLock { $0 = State(origin: origin) }
        }

        static func keys() -> Set<String> {
            state.withLock { $0.keys }
        }

        static func rejectNextWrite() {
            state.withLock { $0.reject = true }
        }

        override class func canInit(with request: URLRequest) -> Bool {
            request.url?.host == "download-fixture.invalid"
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func stopLoading() {}
        override func startLoading() {
            let response: (Int, Data) = Self.state.withLock { state in
                guard let origin = state.origin else { return (500, Data()) }
                do {
                    if request.httpMethod == "GET", request.url?.lastPathComponent.lowercased() == origin.assetID.uuidString.lowercased() {
                        return try (200, JSONSerialization.data(withJSONObject: ["id": origin.assetID.uuidString, "ownerId": origin.ownerID.uuidString,
                                                                                 "type": "IMAGE", "isTrashed": false, "isOffline": false, "isEdited": false, "checksum": origin.serverChecksum]))
                    }
                    if request.httpMethod == "GET", request.url?.lastPathComponent == "metadata" {
                        return try (200, JSONSerialization.data(withJSONObject: state.rows.values.map { try JSONSerialization.jsonObject(with: $0) }))
                    }
                    if request.httpMethod == "PUT", request.url?.path == "/api/assets/metadata" {
                        if state.reject {
                            state.reject = false; return (503, Data())
                        }
                        var body = request.httpBody
                        if body == nil, let stream = request.httpBodyStream {
                            stream.open(); defer { stream.close() }
                            var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
                            while stream.hasBytesAvailable {
                                let count = stream.read(&buffer, maxLength: buffer.count)
                                guard count > 0 else { break }
                                data.append(contentsOf: buffer.prefix(count))
                            }
                            body = data
                        }
                        guard let body, let object = try JSONSerialization.jsonObject(with: body) as? [String: Any],
                              let items = object["items"] as? [[String: Any]], items.count == 1,
                              let key = items.first?["key"] as? String else { return (400, Data()) }
                        state.keys.insert(key)
                        state.rows[key] = try JSONSerialization.data(withJSONObject: items[0])
                        return try (200, JSONSerialization.data(withJSONObject: items))
                    }
                } catch { return (500, Data()) }
                return (500, Data())
            }
            guard let url = request.url, let reply = HTTPURLResponse(url: url, statusCode: response.0, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]) else { return }
            client?.urlProtocol(self, didReceive: reply, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: response.1)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    @MainActor private final class OriginExporter: PhotoBackupResourceExporting {
        let root: URL, bytes: Data, filename: String
        var changed = false
        init(root: URL, bytes: Data, filename: String) {
            self.root = root; self.bytes = bytes; self.filename = filename
        }

        func export(_: PhotoBackupSource, allowCloud _: Bool) async throws -> PhotoBackupResources {
            let folder = root.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("primary.jpg")
            try (changed ? Data("synthetic edited derivative".utf8) : bytes).write(to: file)
            return .init(directory: folder, primary: .init(file: file, name: filename), motion: nil,
                         created: Date(timeIntervalSince1970: 100), modified: Date(timeIntervalSince1970: 100), favorite: false)
        }
    }

    private actor OriginRemote: PhotoBackupUploading {
        let asset: UUID, owner: UUID, checksum: String
        var uploads = 0
        init(asset: UUID, owner: UUID, checksum: String) {
            self.asset = asset; self.owner = owner; self.checksum = checksum
        }

        func asset(_ id: String) async throws -> ManagedAsset {
            guard UUID(uuidString: id) == asset else { throw LibraryWriteError.malformedResponse }
            return .init(id: id, ownerId: owner.uuidString, isFavorite: false, visibility: "timeline", isTrashed: false,
                         type: "IMAGE", originalFileName: "original.jpg", livePhotoVideoId: nil, exifInfo: nil,
                         checksum: checksum, isOffline: false)
        }

        func upload(file _: URL, filename _: String, created _: Date, modified _: Date, favorite _: Bool,
                    hidden _: Bool, livePhotoVideoID _: String?) async throws -> LibraryMutationClient.UploadResult
        {
            uploads += 1
            throw LibraryWriteError.malformedResponse
        }
    }
#endif
