import CryptoKit
import Foundation
import Testing
@testable import Remmich

/// External work is held while an independent SQLite reader checks what the UI has received.
/// Every file, account and server receipt is synthetic; no Photos or network access is involved.
@Suite("Durable backup stage progress")
@MainActor struct PhotoBackupStageProgressTests {
    @Test(arguments: [PhotoBackupSource.Kind.photo, .video, .livePhoto, .rawJPEG])
    func publishesDurableStagesWhileExternalWorkIsStillWaiting(_ kind: PhotoBackupSource.Kind) async throws {
        let fixture = try await StageProgressFixture(kind: kind)
        let publications = StageProgressPublications()
        let worker = PhotoBackupWorker(store: fixture.store, exporter: fixture.exporter)
        let operation = Task {
            try await worker.run(scope: fixture.scope, userID: "synthetic", allowCloud: false,
                                 client: fixture.client, validateContext: {}, progress: publications.record)
        }
        let completion = Task { _ = await operation.result; await fixture.gate.finish() }
        defer { completion.cancel() }
        var events = fixture.gate.events.makeAsyncIterator()
        do {
            for step in expectedSteps(kind) {
                let boundary = await events.next()
                try #require(boundary == step.boundary, "The real worker must reach the next held exporter/uploader/read boundary")
                let persisted = try await fixture.coldJob()
                let published = try #require(publications.values.last)
                #expect(persisted.stage == step.stage)
                #expect(try stageProgressPayload(published.job) == stageProgressPayload(persisted))
                #expect((published.job.rawReceipt != nil) == step.rawReceipt)
                #expect((published.job.jpegReceipt != nil) == step.jpegReceipt)
                #expect(published.result.completed == 0 && published.result.duplicates == 0
                    && published.result.failed == 0 && !published.result.stopped)
                await fixture.gate.release()
            }
            let result = try await operation.value
            let final = try #require(publications.values.last)
            #expect(result.completed == 1 && result.duplicates == 0 && result.failed == 0 && !result.stopped)
            #expect(final.job.stage == .completed && final.result.completed == 1)
            let persisted = try await fixture.coldJob()
            #expect(try stageProgressPayload(final.job) == stageProgressPayload(persisted))
            #expect(await fixture.client.uploadCount == (kind == .livePhoto || kind == .rawJPEG ? 2 : 1))
            try await fixture.close()
        } catch {
            operation.cancel(); await fixture.gate.stop(); _ = await operation.result
            try? await fixture.close()
            throw error
        }
    }

    @Test func aRejectedCheckpointCannotPublishTheNextStageOrStartItsUpload() async throws {
        let fixture = try await StageProgressFixture(kind: .photo)
        let publications = StageProgressPublications()
        let worker = PhotoBackupWorker(store: StageProgressRejectingStore(base: fixture.store), exporter: fixture.exporter)
        let operation = Task {
            try await worker.run(scope: fixture.scope, userID: "synthetic", allowCloud: false,
                                 client: fixture.client, validateContext: {}, progress: publications.record)
        }
        let completion = Task { _ = await operation.result; await fixture.gate.finish() }
        defer { completion.cancel() }
        var events = fixture.gate.events.makeAsyncIterator()
        do {
            try #require(await events.next() == .exporting)
            await fixture.gate.release()
            let result = await operation.result
            guard case .failure = result else {
                Issue.record("A failed persistent checkpoint must escape the worker")
                try await fixture.close()
                return
            }
            #expect(publications.values.map(\.job.stage) == [.exporting])
            #expect(await fixture.client.uploadCount == 0)
            let persisted = try await fixture.coldJob()
            #expect(persisted.stage == .paused && persisted.primaryAssetID == nil)
            try await fixture.close()
        } catch {
            operation.cancel(); await fixture.gate.stop(); _ = await operation.result
            try? await fixture.close()
            throw error
        }
    }

    @Test func aProgressCallbackCannotRetireTheContextAndStillStartAnUpload() async throws {
        let fixture = try await StageProgressFixture(kind: .photo)
        let publications = StageProgressPublications(), context = StageProgressContext()
        let worker = PhotoBackupWorker(store: fixture.store, exporter: fixture.exporter)
        let operation = Task {
            try await worker.run(scope: fixture.scope, userID: "synthetic", allowCloud: false, client: fixture.client,
                                 validateContext: {
                                     if !context.current {
                                         throw LibraryWriteError.changedAccount
                                     }
                                 },
                                 progress: { job, result in
                                     publications.record(job, result)
                                     if job.stage == .uploadingPrimary {
                                         context.current = false
                                     }
                                 })
        }
        let completion = Task { _ = await operation.result; await fixture.gate.finish() }
        defer { completion.cancel() }
        var events = fixture.gate.events.makeAsyncIterator()
        do {
            try #require(await events.next() == .exporting)
            await fixture.gate.release()
            let nextBoundary = await events.next()
            try #require(nextBoundary == nil, "A retired context must never enter the held upload")
            await #expect(throws: LibraryWriteError.self) { try await operation.value }
            #expect(await fixture.client.uploadCount == 0)
            #expect(publications.values.map(\.job.stage) == [.exporting, .uploadingPrimary])
            let persisted = try await fixture.coldJob()
            #expect(persisted.stage == .uploadingPrimary && persisted.primaryAssetID == nil)
            try await fixture.close()
        } catch {
            operation.cancel(); await fixture.gate.stop(); _ = await operation.result
            try? await fixture.close()
            throw error
        }
    }

    private func expectedSteps(_ kind: PhotoBackupSource.Kind) -> [StageProgressStep] {
        switch kind {
        case .photo, .video:
            [.init(.exporting, .exporting), .init(.upload(1), .uploadingPrimary), .init(.asset(1), .verifying)]
        case .livePhoto:
            [.init(.exporting, .exporting), .init(.upload(1), .uploadingMotion),
             .init(.upload(2), .uploadingPrimary), .init(.asset(1), .verifying), .init(.asset(2), .verifying)]
        case .rawJPEG:
            [.init(.exporting, .exporting), .init(.upload(1), .uploadingPrimary),
             .init(.asset(1), .uploadingPrimary), .init(.upload(2), .uploadingPrimary, raw: true),
             .init(.asset(2), .uploadingPrimary, raw: true),
             .init(.asset(3), .verifying, raw: true, jpeg: true), .init(.asset(4), .verifying, raw: true, jpeg: true)]
        }
    }
}

private nonisolated enum StageProgressBoundary: Equatable, Sendable {
    case exporting, upload(Int), asset(Int)
}

private nonisolated struct StageProgressStep {
    let boundary: StageProgressBoundary
    let stage: PhotoBackupJob.Stage
    let rawReceipt: Bool
    let jpegReceipt: Bool

    init(_ boundary: StageProgressBoundary, _ stage: PhotoBackupJob.Stage, raw: Bool = false, jpeg: Bool = false) {
        self.boundary = boundary; self.stage = stage; rawReceipt = raw; jpegReceipt = jpeg
    }
}

@MainActor private final class StageProgressPublications {
    struct Value { let job: PhotoBackupJob; let result: PhotoBackupRunResult }
    var values: [Value] = []
    func record(_ job: PhotoBackupJob, _ result: PhotoBackupRunResult) {
        values.append(.init(job: job, result: result))
    }
}

@MainActor private final class StageProgressContext { var current = true }

/// Finishing the worker closes the event stream, so a missing stage fails instead of waiting forever.
private actor StageProgressGate {
    nonisolated let events: AsyncStream<StageProgressBoundary>
    private let continuation: AsyncStream<StageProgressBoundary>.Continuation
    private var held: CheckedContinuation<Void, Never>?
    private var stopped = false

    init() {
        let pair = AsyncStream<StageProgressBoundary>.makeStream()
        events = pair.stream; continuation = pair.continuation
    }

    func hold(_ boundary: StageProgressBoundary) async {
        guard !stopped else { return }
        await withCheckedContinuation { value in
            held = value
            continuation.yield(boundary)
        }
    }

    func release() {
        let pending = held; held = nil; pending?.resume()
    }

    func finish() {
        continuation.finish()
    }

    func stop() {
        stopped = true; release(); continuation.finish()
    }
}

@MainActor private struct StageProgressFixture {
    let root: URL
    let databaseURL: URL
    let scope: MediaAccountScope
    let store: SQLiteLibraryIndexStore
    let gate: StageProgressGate
    let exporter: StageProgressExporter
    let client: StageProgressClient

    init(kind: PhotoBackupSource.Kind) async throws {
        root = FileManager.default.temporaryDirectory.appending(path: "BackupStageProgress-\(UUID())", directoryHint: .isDirectory)
        databaseURL = root.appending(path: "index.sqlite")
        scope = .init(session: .init(apiURL: URL(string: "https://backup.example.invalid/api")!, accessToken: "synthetic",
                                     userID: "synthetic", userEmail: "synthetic@example.invalid", name: "Synthetic", isAdmin: false,
                                     serverVersion: .init(major: 3, minor: 4, patch: 2, prerelease: nil)))
        store = SQLiteLibraryIndexStore(databaseURL: databaseURL)
        try await store.prepare(scope: scope)
        let pair: PhotoBackupRawJPEGSource? = if kind == .rawJPEG {
            try .init(originals: [
                .init(kind: .photo, uniformTypeIdentifier: "com.adobe.raw-image", originalFilename: "synthetic.dng", pixelWidth: 3, pixelHeight: 2),
                .init(kind: .alternatePhoto, uniformTypeIdentifier: "public.jpeg", originalFilename: "synthetic.jpg", pixelWidth: 3, pixelHeight: 2),
            ], hasAdjustments: false, adjustmentTime: nil)
        } else {
            nil
        }
        var journal = PhotoBackupJournal(namespace: scope.cacheNamespace)
        let source = PhotoBackupSource(localID: "synthetic-source", modifiedAt: kind == .rawJPEG ? Date(timeIntervalSince1970: 100) : nil,
                                       kind: kind, rawJPEG: pair)
        if kind == .rawJPEG {
            // Format 3 requires the saved album selection as well as the RAW/JPEG
            // header. Use the same real scan transition as the complete worker tests.
            let selection = try PhotoBackupAlbumSelection(included: ["synthetic-album"], excluded: [])
            let scan = try selection.scan([.init(id: "synthetic-album", assets: [.init(source: source, capturedAt: nil)])])
            try journal.applyAlbumScan(scan, allowCloud: false)
        } else {
            try journal.enqueue([source])
        }
        try await store.savePhotoBackups(journal, scope: scope)
        gate = StageProgressGate()
        exporter = .init(directory: root.appending(path: "export", directoryHint: .isDirectory), gate: gate)
        client = .init(kind: kind, gate: gate)
    }

    func coldJob() async throws -> PhotoBackupJob {
        let reader = SQLiteLibraryIndexStore(databaseURL: databaseURL)
        try await reader.prepare(scope: scope)
        let journal = try await reader.loadPhotoBackups(scope: scope)
        return try #require(journal.jobs.first)
    }

    /// Only this fixture's namespace is removed, after the worker has fully retired.
    /// The store closes its connection before removing the account's SQLite files.
    func close() async throws {
        try await store.removeAccount(namespace: scope.cacheNamespace)
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }
}

@MainActor private struct StageProgressExporter: PhotoBackupResourceExporting {
    let directory: URL
    let gate: StageProgressGate

    func export(_ source: PhotoBackupSource, allowCloud _: Bool) async throws -> PhotoBackupResources {
        await gate.hold(.exporting)
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let primary = directory.appending(path: "primary")
        let second = directory.appending(path: "second")
        try Data("abc".utf8).write(to: primary)
        try Data("def".utf8).write(to: second)
        return .init(directory: directory,
                     primary: .init(file: primary, name: source.rawJPEG?.raw.originalFilename ?? "synthetic.jpg"),
                     motion: source.kind == .livePhoto ? .init(file: second, name: "synthetic.mov") : nil,
                     created: .distantPast, modified: .distantPast, favorite: false,
                     jpeg: source.rawJPEG.map { .init(file: second, name: $0.jpeg.originalFilename) })
    }
}

private actor StageProgressClient: PhotoBackupUploading {
    let kind: PhotoBackupSource.Kind
    let gate: StageProgressGate
    let primaryID = UUID()
    let secondaryID = UUID()
    private var checksums: [UUID: String] = [:]
    private(set) var uploadCount = 0
    private var assetCount = 0

    init(kind: PhotoBackupSource.Kind, gate: StageProgressGate) {
        self.kind = kind; self.gate = gate
    }

    func upload(file: URL, filename _: String, created _: Date, modified _: Date, favorite _: Bool,
                hidden: Bool, livePhotoVideoID _: String?) async throws -> LibraryMutationClient.UploadResult
    {
        uploadCount += 1
        await gate.hold(.upload(uploadCount))
        try Task.checkCancellation()
        let id = hidden || (kind == .rawJPEG && uploadCount == 2) ? secondaryID : primaryID
        let checksum = try Data(Insecure.SHA1.hash(data: Data(contentsOf: file))).base64EncodedString()
        checksums[id] = checksum
        return .init(id: id.uuidString, status: "created", checksum: checksum)
    }

    func asset(_ id: String) async throws -> ManagedAsset {
        assetCount += 1
        await gate.hold(.asset(assetCount))
        try Task.checkCancellation()
        let assetID = try #require(UUID(uuidString: id))
        return .init(id: id, ownerId: "synthetic", isFavorite: false, visibility: "timeline", isTrashed: false,
                     type: kind == .video || (kind == .livePhoto && assetID == secondaryID) ? "VIDEO" : "IMAGE",
                     originalFileName: "synthetic", livePhotoVideoId: kind == .livePhoto && assetID == primaryID ? secondaryID.uuidString : nil,
                     exifInfo: nil, checksum: checksums[assetID], isOffline: false)
    }
}

private actor StageProgressRejectingStore: PhotoBackupWorkStoring {
    struct Rejected: Error {}
    let base: SQLiteLibraryIndexStore
    init(base: SQLiteLibraryIndexStore) {
        self.base = base
    }

    func nextQueuedPhotoBackup(scope: MediaAccountScope) async throws -> PhotoBackupJob? {
        try await base.nextQueuedPhotoBackup(scope: scope)
    }

    func savePhotoBackupJob(_ job: PhotoBackupJob, scope: MediaAccountScope) async throws {
        if job.stage == .uploadingPrimary {
            throw Rejected()
        }
        try await base.savePhotoBackupJob(job, scope: scope)
    }

    func pausePhotoBackupWork(scope: MediaAccountScope) async throws {
        try await base.pausePhotoBackupWork(scope: scope)
    }
}

private func stageProgressPayload(_ job: PhotoBackupJob) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(job)
}
