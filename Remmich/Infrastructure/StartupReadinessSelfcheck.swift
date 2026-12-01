#if DEBUG
    import Foundation

    /// Temporary account/store only; the source cannot contact any server.
    @MainActor enum StartupReadinessSelfcheck {
        static func run() async throws -> [String: Bool] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("startup-check-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let suite = "startup-check-" + UUID().uuidString
            let preferences = UserDefaults(suiteName: suite)!
            defer { preferences.removePersistentDomain(forName: suite) }
            let account = AccountSession(apiURL: URL(string: "https://startup-fixture.invalid/api")!, accessToken: "synthetic",
                                         userID: UUID().uuidString, userEmail: "fixture@example.invalid", name: "Fixture", isAdmin: false,
                                         serverVersion: .init(major: 3, minor: 4, patch: 2, prerelease: nil))
            let scope = MediaAccountScope(session: account)
            let store = SQLiteLibraryIndexStore(databaseURL: root.appendingPathComponent("catalog.sqlite"))
            try await store.prepare(scope: scope)
            let generation = try await store.beginGeneration(scope: scope)
            func asset(_ id: String, time: Double, visibility: String = "timeline") -> LibraryIndexAssetRecord {
                .init(id: id, ownerID: account.userID, kind: .image, livePhotoVideoID: nil,
                      capturedAt: Date(timeIntervalSince1970: time), uploadedAt: .distantPast, updatedAt: .distantPast,
                      checksum: "fixture", width: 400, height: 300, aspectRatio: 4.0 / 3.0, durationMilliseconds: nil,
                      isFavorite: false, visibility: visibility, isTrashed: false, isOffline: false,
                      bucketKey: "1970-01-01", dayKey: "1970-01-01", weekKey: "1970-W01", monthKey: "1970-01", yearKey: "1970")
            }
            let rows = [asset("old", time: 100), asset("new", time: 110), asset("hidden", time: 120, visibility: "hidden")]
            try await store.upsert(assets: rows, generation: generation, scope: scope)
            _ = try await store.acceptGeneration(generation, watermark: nil, historicalCursor: nil, expectedAssetCount: rows.count, scope: scope)
            let staging = try await store.beginGeneration(scope: scope)
            try await store.upsert(assets: [asset("not-accepted", time: 200)], generation: staging, scope: scope)
            let source = StartupFixtureReader()
            let controller = LibraryIndexController(source: source, store: store, cacheRootURL: root.appendingPathComponent("cache"), preferences: preferences)
            let full = await controller.prepareOpeningTimeline(session: account, limit: 2)
            let single = await controller.prepareOpeningTimeline(session: account, limit: 1)
            let other = AccountSession(apiURL: account.apiURL, accessToken: "synthetic", userID: UUID().uuidString,
                                       userEmail: "other@example.invalid", name: "Other", isAdmin: false, serverVersion: account.serverVersion)
            let foreign = await controller.prepareOpeningTimeline(session: other, limit: 2)
            return await [
                "openingWithoutManagedThumbnailsIsAvailable": full != nil,
                "onlyAcceptedVisibleRowsPublish": Set(full?.assetsByBucket.values.flatMap(\.self).map(\.id) ?? []) == ["old", "new"],
                "openingKeepsItsBound": single?.assetsByBucket.values.reduce(0) { $0 + $1.count } == 1,
                "openingIsNotFullLibraryCertification": full?.isComplete == false && full?.generation == generation,
                "foreignAccountCannotReadOpening": foreign == nil,
                "openingDoesNotReadRemoteOrOriginals": source.calls == 0,
            ]
        }
    }

    private actor StartupFixtureReader: TimelineReading {
        var calls = 0
        func bucketSummaries(query _: TimelineQuery) async throws -> [TimelineBucketSummary] {
            calls += 1; return []
        }

        func assets(in _: TimelineBucketID, query _: TimelineQuery) async throws -> [TimelineAssetSummary] {
            calls += 1; return []
        }

        func memories() async throws -> [TimelineMemorySummary] {
            calls += 1; return []
        }
    }
#endif
