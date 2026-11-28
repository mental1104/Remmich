import AVFoundation
import Photos
import Testing
import UIKit
@testable import Remmich

@Suite("Backup queue local thumbnails", .serialized)
@MainActor
struct PhotoBackupQueueThumbnailTests {
    @Test(arguments: [PhotoBackupSource.Kind.photo, .video, .livePhoto, .rawJPEG])
    func previewsUseOnlyTheSmallThumbnailPort(_ kind: PhotoBackupSource.Kind) async throws {
        let reader = QueueThumbnailTestReader(), scope = queueThumbnailScope()
        let actualLoader = PhotoBackupQueueThumbnailLoader(reader: reader, authorization: { .authorized })
        let image = try await actualLoader.thumbnail(for: queueThumbnailSource(kind), pixels: 1024, expectedScope: scope, currentScope: { scope }, validateContext: {})
        #expect(image === reader.image && reader.thumbnailCalls == 1)
        #expect(reader.pixels == .init(width: 256, height: 256))
        #expect(reader.identities.last?.mediaKind == (kind == .video ? .video : kind == .livePhoto ? .livePhoto : .image))
        #expect(reader.originalCalls == 0 && reader.imageCalls == 0 && actualLoader.activeReadCount == 0)
    }

    @Test(arguments: ["scope", "owner"])
    func cancelledWaiterAndRetiredAccountReleaseEveryPermit(_ mode: String) async throws {
        let reader = QueueThumbnailTestReader(), context = QueueThumbnailTestContext()
        reader.holdsResults = true
        let loader = PhotoBackupQueueThumbnailLoader(reader: reader, authorization: { .authorized }, maximumReads: 1)
        let owner = context.owner, scope = context.scope
        let validate: @MainActor () throws -> Void = {
            guard context.owner == owner else { throw CancellationError() }
        }
        let first = Task { try await loader.thumbnail(for: queueThumbnailSource(), pixels: 112, expectedScope: scope, currentScope: { context.scope }, validateContext: validate) }
        var second: Task<UIImage?, any Error>?
        do {
            try await waitUntil { reader.thumbnailCalls == 1 }
            let waiting = Task { try await loader.thumbnail(for: queueThumbnailSource(), pixels: 112, expectedScope: scope, currentScope: { context.scope }, validateContext: validate) }
            second = waiting
            try await waitUntil { reader.thumbnailCalls == 1 && loader.waitingReadCount == 1 }
            waiting.cancel()
            await #expect(throws: CancellationError.self) { try await waiting.value }
            #expect(loader.activeReadCount == 1 && loader.waitingReadCount == 0)
            if mode == "scope" {
                context.scope = queueThumbnailScope()
            } else {
                context.owner = UUID()
            }
            reader.release()
            await #expect(throws: CancellationError.self) { try await first.value }
            #expect(loader.activeReadCount == 0 && loader.waitingReadCount == 0)
            let image = try await loader.thumbnail(for: queueThumbnailSource(), pixels: 112, expectedScope: context.scope, currentScope: { context.scope }, validateContext: {})
            #expect(image === reader.image && loader.activeReadCount == 0)
            #expect(reader.originalCalls == 0 && reader.imageCalls == 0)
        } catch {
            first.cancel(); second?.cancel(); reader.release(); _ = await first.result
            if let second {
                _ = await second.result
            }
            throw error
        }
    }

    @Test func permissionChangeRejectsALateSmallImage() async throws {
        let reader = QueueThumbnailTestReader(), context = QueueThumbnailTestContext()
        reader.holdsResults = true
        let loader = PhotoBackupQueueThumbnailLoader(reader: reader, authorization: { context.authorization })
        let operation = Task { try await loader.thumbnail(for: queueThumbnailSource(), pixels: 112, expectedScope: context.scope, currentScope: { context.scope }, validateContext: {}) }
        do {
            try await waitUntil { reader.thumbnailCalls == 1 }
            context.authorization = .limited
            reader.release()
            await #expect(throws: PhotoBackupQueueThumbnailError.permission) { try await operation.value }
            #expect(loader.activeReadCount == 0)
        } catch {
            operation.cancel(); reader.release(); _ = await operation.result; throw error
        }
    }

    @Test func missingSavedVersionNeverStartsAPhotosRead() async {
        let reader = QueueThumbnailTestReader(), scope = queueThumbnailScope()
        let actualLoader = PhotoBackupQueueThumbnailLoader(reader: reader, authorization: { .authorized })
        let source = PhotoBackupSource(localID: "synthetic-queue-source", modifiedAt: nil, kind: .photo)
        await #expect(throws: PhotoBackupQueueThumbnailError.unavailable) {
            try await actualLoader.thumbnail(for: source, pixels: 112, expectedScope: scope, currentScope: { scope }, validateContext: {})
        }
        #expect(reader.identities.isEmpty && reader.thumbnailCalls == 0 && actualLoader.activeReadCount == 0)
    }

    @Test func anOldQueueScopeCannotStartAnyPhotosRead() async {
        let reader = QueueThumbnailTestReader(), expected = queueThumbnailScope(), current = queueThumbnailScope()
        let loader = PhotoBackupQueueThumbnailLoader(reader: reader, authorization: { .authorized })
        await #expect(throws: CancellationError.self) {
            try await loader.thumbnail(for: queueThumbnailSource(), pixels: 112, expectedScope: expected, currentScope: { current }, validateContext: {})
        }
        #expect(reader.identities.isEmpty && reader.thumbnailCalls == 0 && loader.activeReadCount == 0)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0 ..< 150 {
            if condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(condition(), "Synthetic thumbnail did not reach the held read")
    }
}

@MainActor
private final class QueueThumbnailTestReader: LocalPhotoMediaReading {
    let image = UIGraphicsImageRenderer(size: .init(width: 2, height: 2)).image { context in
        UIColor.blue.setFill(); context.fill(.init(x: 0, y: 0, width: 2, height: 2))
    }

    var holdsResults = false
    private var waiting: [CheckedContinuation<UIImage?, Never>] = []
    private(set) var identities: [LocalPhotoIdentity] = []
    private(set) var pixels: MediaPixelSize?
    private(set) var thumbnailCalls = 0
    private(set) var originalCalls = 0
    private(set) var imageCalls = 0

    func currentIdentityAsync(for expected: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) async throws -> LocalPhotoIdentity? {
        try validateContext(); identities.append(expected); return expected
    }

    func thumbnail(for _: LocalPhotoIdentity, targetPixels: MediaPixelSize, validateContext: @MainActor () throws -> Void) async throws -> UIImage? {
        try validateContext(); thumbnailCalls += 1; pixels = targetPixels
        if holdsResults {
            return await withCheckedContinuation { waiting.append($0) }
        }
        return image
    }

    func original(for _: LocalPhotoIdentity, validateContext _: @MainActor () throws -> Void) async throws -> UIImage? {
        originalCalls += 1; Issue.record("Queue preview must not request an original"); return nil
    }

    func image(for _: LocalPhotoIdentity, targetPixels _: MediaPixelSize, validateContext _: @MainActor () throws -> Void) async throws -> UIImage? {
        imageCalls += 1; Issue.record("Queue preview must use only the small thumbnail port"); return nil
    }

    func playerItem(for _: LocalPhotoIdentity, validateContext _: @MainActor () throws -> Void) async throws -> AVPlayerItem? {
        Issue.record("Queue preview must not prepare video playback"); return nil
    }

    func release() {
        holdsResults = false
        let pending = waiting; waiting.removeAll()
        for continuation in pending {
            continuation.resume(returning: image)
        }
    }
}

@MainActor
private final class QueueThumbnailTestContext {
    var owner = UUID()
    var scope = queueThumbnailScope()
    var authorization = PHAuthorizationStatus.authorized
}

private nonisolated func queueThumbnailSource(_ kind: PhotoBackupSource.Kind = .photo) -> PhotoBackupSource {
    .init(localID: "synthetic-queue-source", modifiedAt: Date(timeIntervalSince1970: 15), kind: kind)
}

@MainActor
private func queueThumbnailScope() -> MediaAccountScope {
    .init(session: .init(apiURL: URL(string: "https://queue-preview.invalid/api")!, accessToken: "synthetic",
                         userID: UUID().uuidString, userEmail: "test@example.com", name: "Test", isAdmin: false,
                         serverVersion: AccountSession.fixture.serverVersion))
}
