import Foundation
import Testing
@testable import Remmich

/// The production driver/cache use injected metadata and permission ports; no Photos registration,
/// PHAsset fetch, image request, network request or private image is used by these tests.
@Suite("Prepared PhotoKit thumbnail metadata")
@MainActor struct LocalPhotoThumbnailPreparationTests {
    @Test func factoryCacheReadsNeverFetchAndPhotosChangesInvalidateTheKey() async throws {
        let fixture = ThumbnailPreparationFixture()
        let expected = thumbnailPreparationIdentity("first")
        fixture.loader.values[expected.localIdentifier] = thumbnailPreparationObservation(expected)
        #expect(try fixture.reader.cachedThumbnailSourceVersion(for: expected, validateContext: {}) == nil)
        #expect(fixture.loader.calls == 0)
        let prepared = try await fixture.reader.prepareThumbnailSourceVersion(for: expected, validateContext: {})
        try #require(prepared != nil)
        for _ in 0 ..< 1000 {
            #expect(try fixture.reader.cachedThumbnailSourceVersion(for: expected, validateContext: {}) == prepared)
        }
        #expect(fixture.loader.calls == 1)
        fixture.cache.invalidate()
        #expect(try fixture.reader.cachedThumbnailSourceVersion(for: expected, validateContext: {}) == nil)
        #expect(fixture.loader.calls == 1)
        #expect(try await fixture.reader.prepareThumbnailSourceVersion(for: expected, validateContext: {}) == prepared)
        #expect(fixture.loader.calls == 2)
    }

    @Test(arguments: [false, true])
    func permissionChangesCannotReuseTheFormerPreparedKey(_ denied: Bool) async throws {
        let fixture = ThumbnailPreparationFixture()
        let expected = thumbnailPreparationIdentity("first")
        fixture.loader.values[expected.localIdentifier] = thumbnailPreparationObservation(expected)
        _ = try await fixture.reader.prepareThumbnailSourceVersion(for: expected, validateContext: {})
        fixture.permission.access = denied ? nil : .limited
        #expect(try fixture.reader.cachedThumbnailSourceVersion(for: expected, validateContext: {}) == nil)
        fixture.permission.access = .full
        #expect(try fixture.reader.cachedThumbnailSourceVersion(for: expected, validateContext: {}) == nil)
        #expect(fixture.loader.calls == 1)
    }

    @Test(arguments: ["photos-change", "permission", "cancel", "account"])
    func latePreparationCannotPublishAfterRetirement(_ reason: String) async throws {
        let fixture = ThumbnailPreparationFixture()
        let expected = thumbnailPreparationIdentity("first")
        fixture.loader.values[expected.localIdentifier] = thumbnailPreparationObservation(expected)
        fixture.loader.beforeReturn = {
            switch reason {
            case "photos-change": fixture.cache.invalidate()
            case "permission": fixture.permission.access = nil
            case "cancel": fixture.permission.cancelPreparation?()
            default: fixture.permission.contextIsCurrent = false
            }
        }
        defer { fixture.loader.beforeReturn = nil }
        let task = Task {
            try await fixture.reader.prepareThumbnailSourceVersion(for: expected, validateContext: fixture.permission.validate)
        }
        fixture.permission.cancelPreparation = { task.cancel() }
        defer { fixture.permission.cancelPreparation = nil }
        switch reason {
        case "cancel": await #expect(throws: CancellationError.self) { try await task.value }
        case "account": await #expect(throws: LocalMediaMetadataError.sourceChanged) { try await task.value }
        default: #expect(try await task.value == nil)
        }
        #expect(fixture.loader.calls == 1)
        if reason == "account" {
            #expect(throws: LocalMediaMetadataError.sourceChanged) {
                try fixture.reader.cachedThumbnailSourceVersion(for: expected, validateContext: fixture.permission.validate)
            }
        } else {
            #expect(try fixture.reader.cachedThumbnailSourceVersion(for: expected, validateContext: {}) == nil)
        }
    }

    @Test func observationCacheIsBoundedAndNeverRetainsAnAbsentObject() async throws {
        let fixture = ThumbnailPreparationFixture(capacity: 2)
        let first = thumbnailPreparationIdentity("first"), second = thumbnailPreparationIdentity("second"), third = thumbnailPreparationIdentity("third")
        for expected in [first, second, third] {
            fixture.loader.values[expected.localIdentifier] = thumbnailPreparationObservation(expected)
            _ = try await fixture.reader.prepareThumbnailSourceVersion(for: expected, validateContext: {})
        }
        #expect(try fixture.reader.cachedThumbnailSourceVersion(for: first, validateContext: {}) == nil)
        #expect(try fixture.reader.cachedThumbnailSourceVersion(for: second, validateContext: {}) != nil)
        #expect(try fixture.reader.cachedThumbnailSourceVersion(for: third, validateContext: {}) != nil)
        fixture.loader.values.removeValue(forKey: third.localIdentifier)
        #expect(try await fixture.reader.prepareThumbnailSourceVersion(for: third, validateContext: {}) == nil)
        #expect(try fixture.reader.cachedThumbnailSourceVersion(for: third, validateContext: {}) == nil)
        #expect(fixture.loader.calls == 4)
    }

    @Test func oneRenderWaveUsesOneRealBatchAndSingleflightsAnIdenticalID() async throws {
        let wave = ThumbnailBatchGate(), loader = ThumbnailBatchLoader(), epoch = UUID()
        let batcher = LocalPhotoObservationBatcher(loader: { try await loader.load($0) }, coalesce: { await wave.wait() })
        let ids = (0 ..< 12).map { "synthetic-wave-\($0)" }
        let tasks = (ids + [ids[0], ids[0]]).map { id in Task { try await batcher.observation(for: id, epoch: epoch) } }
        defer { wave.open(); tasks.forEach { $0.cancel() } }
        try await thumbnailBatchWait { batcher.pendingIdentityCount == ids.count && batcher.waitingRequestCount == tasks.count }
        wave.open()
        for task in tasks {
            #expect(try await task.value != nil)
        }
        #expect(loader.batches.count == 1)
        #expect(Set(loader.batches[0]) == Set(ids))
        #expect(loader.batches[0].count == ids.count)
    }

    @Test func largeRenderWaveNeverQueriesMoreThan64IDsAtOnce() async throws {
        let wave = ThumbnailBatchGate(), loader = ThumbnailBatchLoader(), epoch = UUID()
        let batcher = LocalPhotoObservationBatcher(loader: { try await loader.load($0) }, coalesce: { await wave.wait() })
        let ids = (0 ..< 129).map { "synthetic-bounded-\($0)" }
        let tasks = ids.map { id in Task { try await batcher.observation(for: id, epoch: epoch) } }
        defer { wave.open(); tasks.forEach { $0.cancel() } }
        try await thumbnailBatchWait { batcher.pendingIdentityCount == ids.count }
        wave.open()
        for task in tasks {
            #expect(try await task.value != nil)
        }
        #expect(loader.batches.map(\.count) == [64, 64, 1])
        #expect(Set(loader.batches.flatMap(\.self)) == Set(ids))
        #expect(loader.batches.flatMap(\.self).count == ids.count)
    }

    @Test func cancelledSharedWaiterRetiresWithoutCancellingTheOtherWaiter() async throws {
        let blocked = ThumbnailBatchGate(), loader = ThumbnailBatchLoader(), epoch = UUID()
        loader.blocked = blocked
        let batcher = LocalPhotoObservationBatcher(loader: { try await loader.load($0) })
        let first = Task { try await batcher.observation(for: "synthetic-shared", epoch: epoch) }
        defer { blocked.open(); first.cancel() }
        try await thumbnailBatchWait { loader.batches.count == 1 }
        let second = Task { try await batcher.observation(for: "synthetic-shared", epoch: epoch) }
        defer { second.cancel() }
        try await thumbnailBatchWait { batcher.waitingRequestCount == 2 }
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        blocked.open()
        #expect(try await second.value != nil)
        #expect(loader.batches == [["synthetic-shared"]])
    }

    @Test func lateEpochBatchCannotPublishOrSatisfyTheNewEpoch() async throws {
        let blocked = ThumbnailBatchGate(), loader = ThumbnailBatchLoader()
        loader.blocked = blocked
        let cache = LocalPhotoMediaObservationCache(observeChanges: false)
        let driver = PhotoKitLocalPhotoMediaDriver(observationCache: cache, authorization: { .full },
                                                   batchObservationLoader: { try await loader.load($0) })
        let reader = PhotoKitLocalPhotoMediaReader(driver: driver), expected = thumbnailPreparationIdentity("epoch")
        let old = Task { try await reader.prepareThumbnailSourceVersion(for: expected, validateContext: {}) }
        defer { blocked.open(); old.cancel() }
        try await thumbnailBatchWait { loader.batches.count == 1 }
        cache.invalidate()
        let fresh = Task { try await reader.prepareThumbnailSourceVersion(for: expected, validateContext: {}) }
        defer { fresh.cancel() }
        // Both callers must register before the old batch returns.
        for _ in 0 ..< 20 {
            await Task.yield()
        }
        blocked.open()
        #expect(try await old.value == nil)
        #expect(try await fresh.value != nil)
        #expect(loader.batches.count == 2)
        #expect(try reader.cachedThumbnailSourceVersion(for: expected, validateContext: {}) != nil)
    }

    @Test func currentIdentityAsyncUsesTheBatchedMetadataPort() async throws {
        let loader = ThumbnailBatchLoader()
        let driver = PhotoKitLocalPhotoMediaDriver(observationCache: .init(observeChanges: false), authorization: { .full },
                                                   batchObservationLoader: { try await loader.load($0) })
        let reader = PhotoKitLocalPhotoMediaReader(driver: driver), expected = thumbnailPreparationIdentity("identity")
        #expect(try await reader.currentIdentityAsync(for: expected, validateContext: {}) == expected)
        #expect(loader.batches == [[expected.localIdentifier]])
    }
}

@MainActor private final class ThumbnailPreparationFixture {
    let cache: LocalPhotoMediaObservationCache
    let permission: ThumbnailPreparationPermission
    let loader: ThumbnailPreparationLoader
    let reader: PhotoKitLocalPhotoMediaReader

    init(capacity: Int = 512) {
        let cache = LocalPhotoMediaObservationCache(capacity: capacity, observeChanges: false)
        let permission = ThumbnailPreparationPermission(), loader = ThumbnailPreparationLoader()
        self.cache = cache; self.permission = permission; self.loader = loader
        let driver = PhotoKitLocalPhotoMediaDriver(observationCache: cache, authorization: { permission.access },
                                                   observationLoader: { id in await loader.load(id) })
        reader = PhotoKitLocalPhotoMediaReader(driver: driver)
    }
}

@MainActor private final class ThumbnailPreparationPermission {
    var access: LocalPhotoMediaObservation.Access? = .full
    var contextIsCurrent = true
    var cancelPreparation: (@MainActor () -> Void)?
    func validate() throws {
        guard contextIsCurrent else { throw LocalMediaMetadataError.sourceChanged }
    }
}

@MainActor private final class ThumbnailBatchGate {
    private var opened = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened {
            return
        }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        opened = true
        let pending = waiting; waiting.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }
}

@MainActor private final class ThumbnailBatchLoader {
    private(set) var batches: [[String]] = []
    var blocked: ThumbnailBatchGate?
    func load(_ ids: [String]) async throws -> [LocalPhotoPreparedMediaObservation] {
        batches.append(ids)
        if let blocked {
            await blocked.wait()
        }
        return ids.map { id in
            let identity = LocalPhotoIdentity(localIdentifier: id, modificationDate: Date(timeIntervalSince1970: 10), mediaKind: .image)
            return .init(observation: thumbnailPreparationObservation(identity), asset: nil)
        }
    }
}

private enum ThumbnailBatchTestError: Error { case timedOut }

@MainActor private func thumbnailBatchWait(_ predicate: @MainActor () -> Bool) async throws {
    for _ in 0 ..< 10000 {
        if predicate() {
            return
        }
        await Task.yield()
    }
    throw ThumbnailBatchTestError.timedOut
}

@MainActor private final class ThumbnailPreparationLoader {
    var values: [String: LocalPhotoMediaObservation] = [:]
    var beforeReturn: (@MainActor () -> Void)?
    private(set) var calls = 0
    func load(_ id: String) -> LocalPhotoMediaObservation? {
        calls += 1; beforeReturn?()
        return values[id]
    }
}

private nonisolated func thumbnailPreparationIdentity(_ id: String) -> LocalPhotoIdentity {
    .init(localIdentifier: "synthetic-" + id, modificationDate: Date(timeIntervalSince1970: 10), mediaKind: .image)
}

private nonisolated func thumbnailPreparationObservation(_ identity: LocalPhotoIdentity) -> LocalPhotoMediaObservation {
    .init(identity: identity, access: .full, adjustmentTime: nil, hasAdjustments: false,
          pixelWidth: 64, pixelHeight: 48, duration: 0, mediaSubtypes: 0)
}
