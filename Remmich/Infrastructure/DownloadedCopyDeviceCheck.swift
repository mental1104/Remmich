#if DEBUG
    import Foundation

    /// Opt-in acceptance of the actual saved Photos object and authenticated server origin.
    /// The queue/database are temporary. The upload port rejects every attempt before HTTP.
    enum DownloadedCopyDeviceCheck {
        @MainActor static func run(media: MediaLibraryController, assetIDs: [UUID]) async throws -> [String: Bool] {
            guard let scope = media.scope, let client = media.management.client else { throw CancellationError() }
            let owner = media.management.generation
            let validate: @MainActor () throws -> Void = {
                try Task.checkCancellation()
                guard media.scope == scope, media.management.generation == owner else { throw CancellationError() }
            }
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("real-download-check-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            var checks: [String: Bool] = [:]
            for (index, id) in assetIDs.enumerated() {
                let prefix = "copy\(index)."
                guard let binding = media.exports.binding(for: id) else {
                    checks[prefix + "bindingReady"] = false; continue
                }
                checks[prefix + "bindingReady"] = true
                let route = try await media.localMediaMatches.resolveDisplayAssociation(assetID: id.uuidString, revision: binding.origin.remoteRevision, using: media.management)
                checks[prefix + "thumbnailRouteUsesSavedPhotosObject"] = route?.source == .downloadReceipt && route?.localIdentity.localIdentifier == binding.photosID
                // Deliberately withhold the cloud ID to exercise the difficult pre-publication window.
                // Asset/resource metadata and exported bytes still come from real PhotoKit.
                let metadata = PhotoKitLocalPhotoMetadataReader(cloudIDs: { _ in [:] })
                let observed = try await metadata.snapshots(for: [binding.photosID], validateContext: validate)
                guard let identity = observed.first?.identity else { checks[prefix + "photosObjectReadable"] = false; continue }
                checks[prefix + "photosObjectReadable"] = true
                let item = TimelineAssetSummary(id: id.uuidString, ownerID: scope.userID, capturedAt: binding.origin.remoteRevision,
                                                uploadedAt: binding.origin.remoteRevision, localOffsetHours: 0,
                                                mediaKind: binding.origin.video ? .video : .image, durationMilliseconds: nil, aspectRatio: 1,
                                                isFavorite: false, visibility: .timeline, livePhotoVideoID: nil, stack: nil,
                                                projectionType: nil, thumbhash: nil, thumbnailRevision: binding.origin.remoteRevision)
                checks[prefix + "downloadButtonAlreadyDownloaded"] = media.exports.saved(item)
                let kind: PhotoBackupSource.Kind = identity.mediaKind == .video ? .video : identity.mediaKind == .livePhoto ? .livePhoto : .photo
                let source = PhotoBackupSource(localID: identity.localIdentifier, modifiedAt: identity.modificationDate, kind: kind)
                let store = SQLiteLibraryIndexStore(databaseURL: root.appendingPathComponent("copy-\(index).sqlite"))
                try await store.prepare(scope: scope)
                var journal = PhotoBackupJournal(namespace: scope.cacheNamespace)
                try journal.enqueue([source])
                try await store.savePhotoBackups(journal, scope: scope)
                let plan = try await PhotoBackupContinuityChecker(store: store, metadata: metadata, serverFirst: true).plan(
                    jobs: journal.jobs, scope: scope, client: client, progress: { _, _ in }, validateContext: validate
                )
                checks[prefix + "freshServerRegistryRecognizesImport"] = plan.downloadOrigins.contains { $0.importID == binding.origin.importID && $0.assetID == id }
                let guarded = DownloadVerificationReadOnlyRemote(client: client)
                let result = try await PhotoBackupWorker(store: store, exporter: PhotoKitBackupResourceExporter()).run(
                    scope: scope, userID: scope.userID, allowCloud: false, client: guarded, preflight: plan,
                    validateContext: validate, progress: { _, _ in }
                )
                let attempts = await guarded.uploadAttempts
                let saved = try await store.loadPhotoBackups(scope: scope).jobs.first
                checks[prefix + "existingWithoutCloudID"] = result.skipped == 1 && result.completed == 0 && saved?.stage == .existing
                checks[prefix + "noUploadAttempt"] = attempts == 0
                checks[prefix + "noFalseOriginalReceipt"] = saved?.primaryAssetID == nil && saved?.primaryChecksum == nil
                checks[prefix + "representationDigestDistinguished"] = binding.origin.tier == .original || binding.origin.serverChecksum != binding.origin.representationChecksum
            }
            return checks
        }
    }

    private actor DownloadVerificationReadOnlyRemote: PhotoBackupUploading {
        let client: LibraryMutationClient
        var uploadAttempts = 0
        init(client: LibraryMutationClient) {
            self.client = client
        }

        func asset(_ id: String) async throws -> ManagedAsset {
            try await client.asset(id)
        }

        func upload(file _: URL, filename _: String, created _: Date, modified _: Date, favorite _: Bool, hidden _: Bool,
                    livePhotoVideoID _: String?) async throws -> LibraryMutationClient.UploadResult
        {
            uploadAttempts += 1
            throw LibraryWriteError.unavailable
        }
    }
#endif
