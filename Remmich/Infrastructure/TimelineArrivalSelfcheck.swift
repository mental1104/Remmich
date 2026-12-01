#if DEBUG
    import Foundation

    /// 隔离服务器变化，但执行真实SQLite接受、自动发现及当前PhotosTimelineStore发布。
    enum TimelineArrivalSelfcheck {
        @MainActor static func run() async throws -> [String: Bool] {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("arrival-check-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let suite = "arrival-check-" + UUID().uuidString
            let preferences = UserDefaults(suiteName: suite)!
            defer { preferences.removePersistentDomain(forName: suite) }
            let account = AccountSession(apiURL: URL(string: "https://arrival-fixture.invalid/api")!, accessToken: "synthetic",
                                         userID: UUID().uuidString, userEmail: "fixture@example.invalid", name: "Fixture", isAdmin: false,
                                         serverVersion: .init(major: 3, minor: 4, patch: 2, prerelease: nil))
            let store = SQLiteLibraryIndexStore(databaseURL: folder.appendingPathComponent("catalog.sqlite"))
            let source = ArrivalSource()
            let photos = PhotosTimelineStore(reader: source, persistentRefreshPolicy: .acceptedIndexPublication)
            let videos = PhotosTimelineStore(reader: source, persistentRefreshPolicy: .acceptedIndexPublication)
            let controller = LibraryIndexController(source: source, store: store, cacheRootURL: folder.appendingPathComponent("cache"), preferences: preferences)
            defer { controller.clearSession() }
            var publishedBeforeMaintenance = false
            controller.acceptedBootstrapDidChange = { [weak controller] bootstrap in
                photos.bootstrap(bootstrap.photos)
                videos.bootstrap(bootstrap.videos)
                publishedBeforeMaintenance = publishedBeforeMaintenance || controller?.status == .indexing
            }
            controller.start(session: account, endpoint: account.apiURL)
            _ = await controller.finishBackgroundSync()
            let before = photos.semanticAssetsSnapshot().count
            await source.addNewMedia()
            // 无重启、无手动refresh、无原片请求，复用生产自动发现入口。
            await controller.discoverServerUpdates(visibleSummaries: photos.bucketSummaries)
            _ = await controller.finishBackgroundSync()
            let current = Set(photos.semanticAssetsSnapshot().map(\.id))
            let videoIDs = Set(videos.semanticAssetsSnapshot().map(\.id))
            let generation = try await store.snapshot(scope: MediaAccountScope(session: account))?.generation
            await controller.discoverServerUpdates(visibleSummaries: photos.bucketSummaries)
            let after = try await store.snapshot(scope: MediaAccountScope(session: account))?.generation
            var checks = ["initialVisible": before == 1, "newPhotoPublished": current.contains("new-photo"),
                          "newVideoPublishedInPhotos": current.contains("new-video"), "newVideoPublishedInVideos": videoIDs == ["new-video"],
                          "oldPhotoPreserved": current.contains("old-photo"), "unchangedSummaryDoesNotReindex": generation == after,
                          "publishedBeforeMaintenance": publishedBeforeMaintenance]
            for legacy in [false, true] {
                let prefix = legacy ? "legacy-" : "certified-"
                let partialURL = folder.appendingPathComponent(prefix + "partial/catalog.sqlite")
                let partialSource = ArrivalSource(partialMode: true)
                let partialStore = SQLiteLibraryIndexStore(databaseURL: partialURL)
                let scope = MediaAccountScope(session: account)
                let sync = LibraryIndexSynchronizer(source: partialSource, store: partialStore)
                _ = try await sync.fullSyncAndVerify(scope: scope)
                if legacy {
                    let certificateURL = partialURL.deletingLastPathComponent().appendingPathComponent("Accounts")
                        .appendingPathComponent(scope.cacheNamespace).appendingPathComponent("partner-timeline-policy.json")
                    try FileManager.default.removeItem(at: certificateURL)
                }
                await partialSource.addNewMedia()
                let partial = try await sync.synchronizeRecent(scope: scope)
                let coldStore = SQLiteLibraryIndexStore(databaseURL: partialURL)
                let snapshot = try await coldStore.snapshot(scope: scope)
                let ids = Set(snapshot?.assets.map(\.id) ?? [])
                checks[prefix + "shortMonthNewPhotoAndVideoPublished"] = ids.isSuperset(of: ["new-photo", "new-video"])
                checks[prefix + "shortMonthOmissionsUseOnlyCertifiedOldRows"] = ids.contains("temporarily-omitted") == !legacy
                checks[prefix + "equalRetainedCountStillIncomplete"] = (legacy || partial.indexedAssetCount == partial.expectedAssetCount) && !partial.isComplete
                let certificate = try await coldStore.loadPartnerTimelineCertificate(scope: scope)
                checks[prefix + "incompleteMonthSurvivesColdCheckpoint"] = certificate?.incompleteBucketKeys == ["2026-11-01"]
                do {
                    _ = try await sync.fullSyncAndVerify(scope: scope)
                    checks[prefix + "fullVerificationStillRejectsShortMonth"] = false
                } catch PartnerTimelinePolicyError.incompleteMonths {
                    checks[prefix + "fullVerificationStillRejectsShortMonth"] = true
                }
                await partialSource.repairMonth()
                let repaired = try await LibraryIndexSynchronizer(source: partialSource, store: coldStore).synchronizeRecent(scope: scope)
                let repairedSnapshot = try await coldStore.snapshot(scope: scope)
                checks[prefix + "completeResponseCanRetireActuallyDeletedRows"] = repaired.isComplete
                    && repairedSnapshot?.assets.contains(where: { $0.id == "temporarily-omitted" }) == false
            }
            return checks
        }
    }

    private actor ArrivalSource: TimelineReading, ManagementTimelineProviding, PartnerTimelinePolicyReading {
        private var added = false
        private let partialMode: Bool
        private var repaired = false
        init(partialMode: Bool = false) {
            self.partialMode = partialMode
        }

        func repairMonth() {
            repaired = true
        }

        func managementTimelineReader() -> any TimelineReading {
            self
        }

        func partnerTimelinePolicy(scope: MediaAccountScope) throws -> PartnerTimelinePolicy {
            try .init(scope: scope, incoming: [])
        }

        func retirePartnerTimelineIndexReads(scope _: MediaAccountScope) {}
        func addNewMedia() {
            added = true
        }

        func bucketSummaries(query _: TimelineQuery) -> [TimelineBucketSummary] {
            [.init(id: .init(rawValue: "2026-11-01"), assetCount: partialMode ? (added ? (repaired ? 3 : 4) : 2) : (added ? 3 : 1))]
        }

        func assets(in _: TimelineBucketID, query _: TimelineQuery) -> [TimelineAssetSummary] {
            [asset("old-photo", .image)] + (added ? [asset("new-photo", .image), asset("new-video", .video)]
                : partialMode ? [asset("temporarily-omitted", .image)] : [])
        }

        func memories() -> [TimelineMemorySummary] {
            []
        }

        private func asset(_ id: String, _ kind: TimelineMediaKind) -> TimelineAssetSummary {
            let date = Date(timeIntervalSince1970: 1_795_000_000)
            return .init(id: id, ownerID: "fixture", capturedAt: date, uploadedAt: date, localOffsetHours: 0,
                         mediaKind: kind, durationMilliseconds: kind == .video ? 3000 : nil, aspectRatio: 1,
                         isFavorite: false, visibility: .timeline, livePhotoVideoID: nil, stack: nil, projectionType: nil,
                         thumbhash: nil, thumbnailRevision: date)
        }
    }
#endif
