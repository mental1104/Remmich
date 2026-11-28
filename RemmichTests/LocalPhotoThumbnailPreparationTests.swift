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
            case "cancel": withUnsafeCurrentTask { $0?.cancel() }
            default: fixture.permission.contextIsCurrent = false
            }
        }
        defer { fixture.loader.beforeReturn = nil }
        let task = Task {
            try await fixture.reader.prepareThumbnailSourceVersion(for: expected, validateContext: fixture.permission.validate)
        }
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
    func validate() throws {
        guard contextIsCurrent else { throw LocalMediaMetadataError.sourceChanged }
    }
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
