import AVFoundation
import CryptoKit
import Foundation
import Observation
import OSLog
import Photos
import UIKit
import UniformTypeIdentifiers

@MainActor
@Observable
final class MediaExportController: NSObject {
    private(set) var journal = MediaExportJournal()
    private(set) var ready = false
    private(set) var message: String?
    private(set) var verifiedReceiptKeys = Set<String>()
    private(set) var savedAssetRevisions = Set<String>()
    private(set) var downloadBindings: [MediaDownloadBinding] = [] {
        didSet {
            bindingsByAsset = Dictionary(downloadBindings.filter { $0.identity != nil }.map { ($0.origin.assetID, $0) }, uniquingKeysWith: { _, newest in newest })
        }
    }

    @ObservationIgnored private var bindingsByAsset: [UUID: MediaDownloadBinding] = [:]
    func binding(for id: UUID) -> MediaDownloadBinding? {
        ready ? bindingsByAsset[id] : nil
    }

    @ObservationIgnored private var originReconciliation: Task<Void, Never>?

    @ObservationIgnored private var deletedReceiptKeys = Set<String>()
    var detailReader: (any AssetDetailReading)?
    @ObservationIgnored private(set) weak var media: MediaLibraryController?
    @ObservationIgnored private var scope: MediaAccountScope?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private let store: SQLiteLibraryIndexStore
    @ObservationIgnored private let files = MediaExportFiles()
    @ObservationIgnored private let photos: any MediaPhotosWriting
    @ObservationIgnored private let transfers: LibraryTransferQueue
    @ObservationIgnored private var foregroundWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    @ObservationIgnored private var foregroundAvailable = UIApplication.shared.applicationState == .active
    @ObservationIgnored private var networkAvailable = true
    @ObservationIgnored private var cancellationTasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var submission: Task<Void, Never>?
    @ObservationIgnored private var permissionIntents = Set<UUID>()
    @ObservationIgnored private var worker: Task<Void, Never>?
    @ObservationIgnored private var recovery: Task<Void, Never>?
    @ObservationIgnored private var configuring: Task<Void, Never>?
    @ObservationIgnored private var retiringWorkers: [Task<Void, Never>] = []
    @ObservationIgnored private var writing: Task<Void, Error>?
    private var runningID: UUID?
    @ObservationIgnored private var observingPhotos = false
    private static let logger = Logger(subsystem: "io.github.ender-wang.Remmich", category: "MediaExport")

    init(store: SQLiteLibraryIndexStore = .init(), photos: any MediaPhotosWriting = MediaPhotosWriter(),
         transfers: LibraryTransferQueue = .exports)
    {
        self.store = store
        self.photos = photos
        self.transfers = transfers
        super.init()
    }

    /// A receiving device can discover this binding during backup before the downloading device
    /// has published a cloud ID. The worker has already persisted and byte-verified the copy.
    func acceptDownloadedBinding(_ binding: MediaDownloadBinding) {
        guard ready, let scope, binding.origin.ownerID == UUID(uuidString: scope.userID),
              let media, media.scope == scope else { return }
        downloadBindings.removeAll { $0.origin.importID == binding.origin.importID }
        downloadBindings.append(binding)
        media.localMediaMatches.acceptDownloadedBinding(binding, using: media.management)
        reconcileDownloadOrigins()
    }

    #if DEBUG
        @ObservationIgnored private var originDiagnosticHistory: [[String: Any]] = []
        private func writeOriginDiagnostics(_ state: String, error: Error? = nil) {
            originDiagnosticHistory.append(["state": state, "at": Date().timeIntervalSince1970, "errorDomain": error.map { ($0 as NSError).domain } ?? "", "errorCode": error.map { ($0 as NSError).code } ?? 0])
            if originDiagnosticHistory.count > 16 {
                originDiagnosticHistory.removeFirst(originDiagnosticHistory.count - 16)
            }
            let payload: [String: Any] = ["history": originDiagnosticHistory, "state": state, "recordedAt": Date().timeIntervalSince1970,
                                          "ready": ready, "foreground": foregroundAvailable, "bindingCount": downloadBindings.count,
                                          "identifiedCount": downloadBindings.filter { $0.identity != nil }.count,
                                          "publishedCount": downloadBindings.filter(\.cloudPublished).count,
                                          "photosReadAccess": PHPhotoLibrary.authorizationStatus(for: .readWrite).rawValue,
                                          "taskExists": originReconciliation != nil, "scopeMatches": media?.scope == scope,
                                          "errorDomain": error.map { ($0 as NSError).domain } ?? "", "errorCode": error.map { ($0 as NSError).code } ?? 0]
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]) {
                try? data.write(to: URL.documentsDirectory.appendingPathComponent("remmich-download-origin-diagnostics.json"), options: .atomic)
            }
        }
    #endif

    /// Public Photos metadata only; retry is durable across launches and account-scoped.
    func reconcileDownloadOrigins() {
        #if DEBUG
            writeOriginDiagnostics("requested")
        #endif
        guard ready, foregroundAvailable, originReconciliation == nil, !downloadBindings.isEmpty,
              let scope, let media else { return }
        let owner = generation
        originReconciliation = Task { @MainActor [weak self, weak media] in
            guard let self, let media else { return }
            defer {
                if generation == owner {
                    originReconciliation = nil
                }
            }
            var attempt = 0
            while !Task.isCancelled {
                guard generation == owner, self.scope == scope, media.scope == scope, foregroundAvailable else { return }
                let pending = downloadBindings.filter { !$0.cloudPublished || $0.identity == nil }
                let reader = PhotoKitLocalPhotoMetadataReader()
                bindingBatches: for offset in stride(from: 0, to: pending.count, by: 64) {
                    let batch = Array(pending[offset ..< min(offset + 64, pending.count)])
                    // Local Photos identity must become durable before the potentially slow,
                    // uncancellable public iCloud-ID mapping call. No media pixels are read here.
                    let bootstrap = batch.filter { $0.identity == nil }
                    if !bootstrap.isEmpty {
                        do {
                            #if DEBUG
                                writeOriginDiagnostics("readingLocalIdentity")
                            #endif
                            let local = PhotoKitLocalPhotoMetadataReader(cloudIDs: { _ in [:] })
                            let observed = try await local.snapshots(for: Array(Set(bootstrap.map(\.photosID))).sorted(), validateContext: {
                                guard self.generation == owner, self.scope == scope, media.scope == scope else { throw CancellationError() }
                            })
                            for snapshot in observed {
                                for saved in bootstrap where saved.photosID == snapshot.identity.localIdentifier {
                                    var value = saved
                                    value.modifiedAt = snapshot.identity.modificationDate
                                    value.kind = snapshot.identity.mediaKind == .video ? "video" : snapshot.identity.mediaKind == .livePhoto ? "livePhoto" : "image"
                                    try await store.saveDownloadBinding(value, scope: scope)
                                    guard generation == owner, media.scope == scope else { return }
                                    if let index = downloadBindings.firstIndex(where: { $0.origin.importID == value.origin.importID }) {
                                        downloadBindings[index] = value
                                    }
                                    media.localMediaMatches.acceptDownloadedBinding(value, using: media.management)
                                }
                            }
                            #if DEBUG
                                writeOriginDiagnostics(observed.isEmpty ? "localObjectMissing" : "localIdentityPersisted")
                            #endif
                        } catch is CancellationError { return }
                        catch {
                            #if DEBUG
                                writeOriginDiagnostics("localIdentityReadFailed", error: error)
                            #endif
                            continue
                        }
                    }
                    let snapshots: [LocalPhotoSnapshot]
                    do {
                        #if DEBUG
                            writeOriginDiagnostics("readingCloudIdentity")
                        #endif
                        snapshots = try await reader.snapshots(for: Array(Set(batch.map(\.photosID))).sorted(), validateContext: {
                            guard self.generation == owner, self.scope == scope, media.scope == scope else { throw CancellationError() }
                        })
                    } catch is CancellationError { return }
                    catch {
                        #if DEBUG
                            writeOriginDiagnostics("cloudIdentityReadFailed", error: error)
                        #endif
                        continue
                    }
                    let byID = Dictionary(snapshots.map { ($0.identity.localIdentifier, $0) }, uniquingKeysWith: { first, _ in first })
                    for saved in batch {
                        guard let snapshot = byID[saved.photosID] else { continue }
                        do {
                            var value = saved
                            value.modifiedAt = snapshot.identity.modificationDate
                            value.kind = snapshot.identity.mediaKind == .video ? "video" : snapshot.identity.mediaKind == .livePhoto ? "livePhoto" : "image"
                            if value.origin.metadata == nil {
                                value.origin.metadata = try snapshot.mobileMetadata()
                            }
                            if value != saved {
                                try await store.saveDownloadBinding(value, scope: scope)
                                guard generation == owner, media.scope == scope else { return }
                                if let index = downloadBindings.firstIndex(where: { $0.origin.importID == value.origin.importID }) {
                                    downloadBindings[index] = value
                                }
                                media.localMediaMatches.acceptDownloadedBinding(value, using: media.management)
                            }
                            if value.origin.metadata != nil, !value.cloudPublished, networkAvailable, let client = media.management.client {
                                try await client.recordDownloadOrigin(value.origin)
                                guard generation == owner, media.scope == scope else { return }
                                value.cloudPublished = true
                                try await store.saveDownloadBinding(value, scope: scope)
                                if let index = downloadBindings.firstIndex(where: { $0.origin.importID == value.origin.importID }) {
                                    downloadBindings[index] = value
                                }
                                media.localMediaMatches.originalBackupEvidenceDidChange(using: media.management)
                            }
                        } catch is CancellationError { return }
                        catch {
                            // One unavailable server must not generate a failing request for every pending import.
                            if error is URLError {
                                break bindingBatches
                            }
                            if case let LibraryWriteError.http(status) = error, status == 408 || status == 429 || (500 ... 599).contains(status) {
                                break bindingBatches
                            }
                            // Keep invalid/unknown reporting pending; it never grants upload permission.
                        }
                    }
                }
                #if DEBUG
                    writeOriginDiagnostics("waitingForCloudIdentity")
                #endif
                if downloadBindings.allSatisfy({ $0.cloudPublished && $0.identity != nil }) {
                    #if DEBUG
                        writeOriginDiagnostics("completed")
                    #endif
                    return
                }
                attempt = min(attempt + 1, 5)
                do { try await Task.sleep(for: .seconds(min(10 * (1 << attempt), 300))) } catch { return }
            }
        }
    }

    @concurrent private static func downloadDigest(_ file: URL) async throws -> String {
        let reader = try FileHandle(forReadingFrom: file); defer { try? reader.close() }
        var hash = Insecure.SHA1()
        while let bytes = try reader.read(upToCount: 1_048_576), !bytes.isEmpty {
            try Task.checkCancellation(); hash.update(data: bytes)
        }
        return Data(hash.finalize()).base64EncodedString()
    }

    var activeCount: Int {
        journal.jobs.filter(\.stage.isActive).count
    }

    var jobs: [MediaExportJob] {
        journal.jobs
    }

    var latestCompletedDownload: MediaExportJob? {
        journal.jobs.lazy.filter { $0.stage == .completed }.max {
            let first = $0.finishedAt ?? $0.startedAt
            let second = $1.finishedAt ?? $1.startedAt
            return first == second ? $0.id.uuidString < $1.id.uuidString : first < second
        }
    }

    func configure(media: MediaLibraryController, scope: MediaAccountScope) {
        self.media = media
        guard self.scope != scope else { return }
        reset()
        self.media = media
        self.scope = scope
        let owner = generation
        let previousWrites = writing
        let previousWorkers = retiringWorkers
        configuring = Task { [self] in
            do {
                for task in previousWorkers {
                    await task.value
                }
                _ = try? await previousWrites?.value
                guard generation == owner else { return }
                retiringWorkers.removeAll()
                // Opening an authenticated account initializes its storage;
                // later journal writes must never recreate a deleted account.
                try await store.prepare(scope: scope)
                guard generation == owner else { return }
                var loaded = try await store.loadMediaExports(scope: scope)
                guard generation == owner else { return }
                loaded.retireDerivativeSaves(reason: L10n.string(MediaExportFailure.originalsOnly.localizedDescription))
                for index in loaded.jobs.indices where loaded.jobs[index].stage.isActive {
                    let committing = loaded.jobs[index].stage == .saving
                    loaded.jobs[index].stage = committing ? .uncertain : .queued
                    loaded.jobs[index].error = committing
                        ? "The app closed during a Photos save. Check the Remmich album before starting another save."
                        : nil
                }
                journal = loaded
                try await persist()
                guard generation == owner else { return }
                downloadBindings = try await store.downloadBindings(scope: scope)
                guard generation == owner else { return }
                ready = true
                for binding in downloadBindings {
                    media.localMediaMatches.acceptDownloadedBinding(binding, using: media.management)
                }
                reconcileDownloadOrigins()

                await transfers.retainExports(operationIDs: Set(loaded.jobs.filter { $0.stage != .completed && $0.stage != .cancelled }.map(\.id)), namespace: scope.cacheNamespace)
                for job in loaded.jobs where job.stage == .paused || job.stage.isActive {
                    if job.stage == .paused {
                        try await transfers.pauseExport(operationID: job.id, namespace: scope.cacheNamespace)
                    } else {
                        try await transfers.resumeExport(operationID: job.id, namespace: scope.cacheNamespace)
                    }
                    guard generation == owner else { return }
                }
                guard generation == owner else { return }
                await transfers.setExportHandler { [weak self] update in
                    Task { @MainActor in self?.applyTransferUpdate(update, owner: owner) }
                }
                await scheduleTransfers().value
                guard generation == owner else { return }
                pump()
                let protectedJobs = Set(loaded.jobs.filter { $0.stage.isActive || $0.stage == .paused || $0.stage == .uncertain }.map(\.id))
                let cleanup = await files.prune(namespace: scope.cacheNamespace, keeping: protectedJobs)
                Self.logger.info("Export staging recovery removed=\(cleanup.removed) failed=\(cleanup.failed)")
                guard generation == owner else { return }
                await reconcile()
                Self.logger.info("Export restored jobs=\(loaded.jobs.count) receipts=\(loaded.receipts.count)")
            } catch {
                guard generation == owner else { return }
                message = "Download history could not be opened: \(error.localizedDescription)"
                Self.logger.error("Export restore failed code=\((error as NSError).code) detail=\(error.localizedDescription, privacy: .private)")
            }
        }
    }

    func reset() {
        let oldScope = scope
        generation = UUID()
        originReconciliation?.cancel(); originReconciliation = nil
        downloadBindings = []

        recovery?.cancel()
        recovery = nil
        configuring?.cancel()
        if let worker {
            if journal.jobs.first(where: { $0.id == runningID })?.stage != .saving {
                worker.cancel()
            }
            retiringWorkers.append(worker)
        }
        worker = nil
        if let submission {
            submission.cancel()
            retiringWorkers.append(submission)
        }
        submission = nil
        retiringWorkers.append(contentsOf: cancellationTasks.values)
        cancellationTasks.removeAll()
        permissionIntents.removeAll()
        let waiting = foregroundWaiters.values
        foregroundWaiters.removeAll()
        for waiter in waiting {
            waiter.resume(throwing: CancellationError())
        }
        if let oldScope {
            let transfers = transfers
            retiringWorkers.append(Task { await transfers.invalidate(namespace: oldScope.cacheNamespace) })
        }
        runningID = nil
        scope = nil
        media = nil
        ready = false
        journal = .init()
        verifiedReceiptKeys = []
        savedAssetRevisions = []
        deletedReceiptKeys = []
        message = nil
        detailReader = nil
        if observingPhotos {
            PHPhotoLibrary.shared().unregisterChangeObserver(self); observingPhotos = false
        }
    }

    func retryLoading() {
        guard let media, let scope else { return }
        self.scope = nil
        configure(media: media, scope: scope)
    }

    func saved(_ asset: TimelineAssetSummary) -> Bool {
        _ = media?.localMediaMatches.revision
        return savedAssetRevisions.contains("\(asset.id)|\(asset.thumbnailRevision.timeIntervalSince1970)")
            || media?.localMediaMatches.hasLocalPhotoIdentity(assetID: asset.id, revision: asset.thumbnailRevision) == true
    }

    func isDownloading(_ asset: TimelineAssetSummary) -> Bool {
        journal.jobs.contains { $0.assetID == asset.id && $0.revision == asset.thumbnailRevision && $0.stage.isActive }
    }

    func activeJob(assetID: String) -> MediaExportJob? {
        journal.jobs.first { $0.assetID == assetID && ($0.stage.isActive || $0.stage == .paused) }
    }

    func isSaved(asset: TimelineAssetSummary, tier: MediaExportTier) -> Bool {
        journal.receipts.contains { $0.assetID == asset.id && $0.revision == asset.thumbnailRevision && $0.tier == tier && verifiedReceiptKeys.contains($0.key) }
    }

    /// assetID/revision/tier定位现存Photos回执；requiredSourceMode为展示所需模式，nil保留显式原片/已保存库旧读取。
    /// 缺失或不匹配模式返回nil，原记录和Photos文件不变；不把legacy unknown当成已编辑图。
    func savedReceipt(assetID: String, revision: Date, tier: MediaExportTier,
                      requiredSourceMode: MediaExportSourceMode? = nil) -> MediaPhotosReceipt?
    {
        guard ready else { return nil }
        // A receipt locates the resource; PhotoKit verifies current readability.
        // Album membership governs the saved badge, not local-file reuse.
        return journal.receipts.first {
            $0.assetID == assetID && $0.revision == revision && $0.tier == tier
                && (requiredSourceMode == nil || $0.sourceMode == requiredSourceMode)
        }
    }

    /// assetID/revision/tier定位实际离线文件，requiredSourceMode可限定展示模式；返回nil表示不可安全复用，不联网。
    func localImageData(assetID: String, revision: Date, tier: MediaExportTier,
                        requiredSourceMode: MediaExportSourceMode? = nil) async throws -> Data?
    {
        guard let receipt = savedReceipt(assetID: assetID, revision: revision, tier: tier, requiredSourceMode: requiredSourceMode) else { return nil }
        let owner = generation
        let data = try await photos.localImageData(receipt: receipt)
        guard owner == generation else { throw CancellationError() }
        return data
    }

    func localVideoAsset(assetID: String, revision: Date, tier: MediaExportTier) async throws -> AVURLAsset? {
        guard let receipt = savedReceipt(assetID: assetID, revision: revision, tier: tier) else { return nil }
        let owner = generation
        let asset = try await photos.localVideoAsset(receipt: receipt)
        guard owner == generation else { throw CancellationError() }
        return asset
    }

    /// asset/tier固定显式保存范围，detail可补元数据，expectedNamespace拒绝旧账号操作；新任务记录真实请求模式。
    /// 已有未知模式回执仍阻止自动重复导入，并提示到Saved Photos查看，不删除旧Photos或静默认领其编辑状态。
    func enqueue(asset: TimelineAssetSummary, tier: MediaExportTier, detail: AssetDetail? = nil, expectedNamespace: String? = nil) {
        if let expectedNamespace, scope?.cacheNamespace != expectedNamespace {
            return
        }
        guard ready else { message = "Downloads are still loading. Try again shortly."; return }
        guard MediaExportTier.choices(video: asset.mediaKind == .video, live: asset.livePhotoVideoID != nil).contains(tier) else { return }
        guard !saved(asset) else { message = nil; return }
        if let matching = media?.localMediaMatches, matching.requiresConfirmedPhotoSource, !matching.sourcePolicyReady {
            message = "Checking Photos availability. Try again shortly."
            return
        }
        let job = MediaExportJob(id: UUID(), assetID: asset.id, revision: asset.thumbnailRevision, capturedAt: asset.capturedAt,
                                 localOffsetHours: asset.localOffsetHours, video: asset.mediaKind == .video,
                                 motionID: asset.livePhotoVideoID, tier: tier, metadata: .init(assetID: asset.id, detail: detail),
                                 sourceMode: tier.requestSourceMode)
        guard !journal.jobs.contains(where: { $0.assetID == job.assetID && $0.revision == job.revision && ($0.stage.isActive || $0.stage == .paused || $0.stage == .uncertain) }) else {
            message = "This save is already tracked in Downloads."
            return
        }
        // Downloaded is one asset-level state, including older saved qualities. Unknown
        // Photos access must not turn an old receipt into permission to create a second copy.
        let receipts = journal.receipts.filter { $0.assetID == job.assetID && $0.revision == job.revision }
        if receipts.contains(where: { !deletedReceiptKeys.contains($0.key) }) {
            message = "A saved copy may already exist in Photos. Check Photos access before downloading again."
            return
        }
        let deleted = Set(receipts.map(\.key))
        journal.receipts.removeAll { deleted.contains($0.key) }
        deletedReceiptKeys.subtract(deleted)
        journal.jobs.insert(job, at: 0)
        permissionIntents.insert(job.id)
        Self.logger.info("Export job=\(job.id.uuidString, privacy: .public) enqueue tier=\(tier.rawValue, privacy: .public) video=\(job.video) live=\(job.motionID != nil)")
        message = nil
        let owner = generation
        let pending = writeSnapshot()
        Task {
            do {
                try await pending.value; if generation == owner {
                    await scheduleTransfers().value
                    pump()
                }
            } catch {
                if generation == owner {
                    message = error.localizedDescription
                }
            }
        }
    }

    /// Uses export preparation and transfer ownership without creating a Photos
    /// job, requesting authorization, or marking the asset as downloaded.
    /// selection固定当前分享规格与资源，progress报告准备进度；只给新临时任务标记请求模式，原片分享沿用原路径。
    func prepareShare(_ selection: MediaShareSelection,
                      progress: @escaping @MainActor @Sendable (Int64, Int64) -> Void = { _, _ in }) async throws -> MediaShareFile
    {
        guard let scope, let media, selection.namespace == scope.cacheNamespace else { throw CancellationError() }
        let owner = generation
        if !ready {
            await configuring?.value
        }
        try Task.checkCancellation()
        guard generation == owner else { throw CancellationError() }
        guard ready else { throw MediaExportFailure.message("Export preparation is unavailable. Try again shortly.") }
        let operation = UUID()
        let asset = selection.asset
        var detail = selection.detail
        if detail == nil {
            detail = await detailReader?.cachedAssetDetail(id: asset.id)
        }
        try Task.checkCancellation()
        guard generation == owner else { throw CancellationError() }
        let job = MediaExportJob(id: operation, assetID: asset.id, revision: asset.thumbnailRevision,
                                 capturedAt: asset.capturedAt, localOffsetHours: asset.localOffsetHours,
                                 video: selection.isVideo, motionID: nil, tier: selection.tier,
                                 metadata: .init(assetID: asset.id, detail: detail), sourceMode: selection.tier.requestSourceMode)
        let root = try await files.directory(namespace: scope.cacheNamespace, job: operation)
        do {
            try Task.checkCancellation()
            guard generation == owner else { throw CancellationError() }
            Self.logger.info("Share preparation started tier=\(selection.tier.rawValue, privacy: .public) video=\(selection.isVideo)")
            let output: URL
            if selection.isVideo || selection.tier == .original {
                let input: URL = if selection.isVideo,
                                    let local = try await localVideoAsset(assetID: asset.id, revision: asset.thumbnailRevision, tier: .playback)
                {
                    try await files.copy(local.url, directory: root, name: "media.\(local.url.pathExtension)")
                } else if !selection.isVideo,
                          let data = try await localImageData(assetID: asset.id, revision: asset.thumbnailRevision, tier: .original)
                {
                    try await files.stage(data: data, directory: root, name: "media.data")
                } else {
                    try await resolve(job, assetID: asset.id, tier: selection.tier, name: "media",
                                      root: root, media: media, owner: owner, tracked: false, progress: progress)
                }
                try Task.checkCancellation()
                guard generation == owner else { throw CancellationError() }
                if selection.isVideo {
                    output = try await files.prepareVideo(input, job: job, expectedPixels: selection.videoPixelSize)
                } else {
                    output = try await files.prepareOriginalShare(input, job: job)
                }
            } else {
                guard let bitmap = selection.image?.cgImage else { throw MediaExportFailure.message("Wait for an image to load before sharing.") }
                let data = await media.exportCachedData(assetID: asset.id, revision: asset.thumbnailRevision, tier: selection.tier)
                try Task.checkCancellation()
                guard generation == owner else { throw CancellationError() }
                output = try await files.prepareSharedImage(data: data, image: bitmap, orientation: selection.imageOrientation,
                                                            directory: root, job: job)
            }
            try Task.checkCancellation()
            guard generation == owner else { throw CancellationError() }
            await transfers.finishExport(operationID: operation, namespace: scope.cacheNamespace)
            return MediaShareFile(url: output, directory: root, files: files)
        } catch {
            await transfers.finishExport(operationID: operation, namespace: scope.cacheNamespace)
            await files.remove(root)
            if error is CancellationError || (error as NSError).code == NSURLErrorCancelled {
                Self.logger.info("Share preparation cancelled")
            } else {
                Self.logger.error("Share preparation failed code=\((error as NSError).code)")
            }
            throw error
        }
    }

    func cancel(_ id: UUID) {
        guard let index = journal.jobs.firstIndex(where: { $0.id == id }), journal.jobs[index].canCancel else { return }
        journal.jobs[index].stage = .cancelled
        journal.jobs[index].error = nil
        journal.jobs[index].finishedAt = Date()
        if runningID == id {
            worker?.cancel()
        }
        if let scope {
            let transfers = transfers
            let previous = cancellationTasks[id]
            cancellationTasks[id] = Task {
                await previous?.value
                await transfers.finishExport(operationID: id, namespace: scope.cacheNamespace)
            }
        }
        scheduleSaveOrReport()
    }

    func pause(_ id: UUID) {
        guard ready, let scope, let index = journal.jobs.firstIndex(where: { $0.id == id }), journal.jobs[index].canPause else { return }
        journal.jobs[index].stage = .paused
        journal.jobs[index].error = nil
        let owner = generation
        let pending = writeSnapshot()
        let importer = runningID == id ? worker : nil
        let submitted = submission
        let previous = cancellationTasks[id]
        cancellationTasks[id] = Task {
            await previous?.value
            do {
                try await pending.value
                await submitted?.value
                guard generation == owner, journal.jobs.contains(where: { $0.id == id && $0.stage == .paused }) else { return }
                // Stop new direct submissions before fencing native callbacks.
                // Cancellation only detaches the importer; it keeps resources.
                importer?.cancel()
                try await transfers.pauseExport(operationID: id, namespace: scope.cacheNamespace)
                await importer?.value
                Self.logger.info("Export job=\(id.uuidString, privacy: .public) paused")
            } catch {
                guard generation == owner else { return }
                message = "The download could not be paused: \(error.localizedDescription)"
            }
        }
    }

    func resume(_ id: UUID) {
        guard ready, let scope, journal.jobs.contains(where: { $0.id == id && $0.tier.canSaveToPhotos && $0.stage == .paused }) else { return }
        let owner = generation
        let previous = cancellationTasks[id]
        cancellationTasks[id] = Task {
            await previous?.value
            guard generation == owner, let index = journal.jobs.firstIndex(where: { $0.id == id }), journal.jobs[index].stage == .paused else { return }
            do {
                // Persist user intent before re-enabling OS-owned downloads.
                journal.jobs[index].stage = .queued
                journal.jobs[index].finishedAt = nil
                journal.jobs[index].error = nil
                try await persist()
                guard generation == owner, journal.jobs.contains(where: { $0.id == id && $0.stage == .queued }) else { return }
                try await transfers.resumeExport(operationID: id, namespace: scope.cacheNamespace)
                await scheduleTransfers().value
                guard generation == owner else { return }
                Self.logger.info("Export job=\(id.uuidString, privacy: .public) resumed")
                pump()
            } catch {
                guard generation == owner else { return }
                message = "The download could not be resumed: \(error.localizedDescription)"
            }
        }
    }

    func retry(_ id: UUID) {
        guard ready, runningID != id, let index = journal.jobs.firstIndex(where: { $0.id == id }), journal.jobs[index].canRetry else { return }
        journal.jobs[index].stage = .queued
        journal.jobs[index].startedAt = Date()
        journal.jobs[index].inactiveSince = nil
        journal.jobs[index].inactiveDuration = nil
        journal.jobs[index].finishedAt = nil
        journal.jobs[index].error = nil
        journal.jobs[index].received = 0
        journal.jobs[index].expected = 0
        journal.jobs[index].transferAttempt = UUID()
        permissionIntents.insert(id)
        let owner = generation
        let pending = writeSnapshot()
        let cancellation = cancellationTasks.removeValue(forKey: id)
        let transfers = transfers
        let namespace = scope?.cacheNamespace
        let cleanup = Task {
            await cancellation?.value
            if let namespace {
                await transfers.finishExport(operationID: id, namespace: namespace)
            }
        }
        cancellationTasks[id] = cleanup
        Task {
            do {
                await cleanup.value
                try await pending.value; if generation == owner {
                    await scheduleTransfers().value
                    pump()
                }
            } catch {
                if generation == owner {
                    message = error.localizedDescription
                }
            }
        }
    }

    func canRetry(_ job: MediaExportJob) -> Bool {
        job.canRetry && runningID != job.id
    }

    func clearHistory() {
        guard ready else { return }
        let removed = journal.jobs.filter { canRemoveHistory($0) }
        let ids = Set(removed.map(\.id))
        journal.jobs.removeAll { ids.contains($0.id) }
        if let scope {
            let transfers = transfers
            for job in removed {
                cancellationTasks[job.id] = Task { await transfers.finishExport(operationID: job.id, namespace: scope.cacheNamespace) }
            }
        }
        scheduleSaveOrReport()
    }

    func canRemoveHistory(_ job: MediaExportJob) -> Bool {
        (!job.stage.isActive || job.stage == .waiting) && job.stage != .paused && job.stage != .uncertain && runningID != job.id
    }

    func removeHistory(_ id: UUID) {
        guard ready, let index = journal.jobs.firstIndex(where: { $0.id == id }), canRemoveHistory(journal.jobs[index]) else { return }
        journal.jobs.remove(at: index)
        if let scope {
            let transfers = transfers
            cancellationTasks[id] = Task { await transfers.finishExport(operationID: id, namespace: scope.cacheNamespace) }
        }
        // Receipts remain authoritative for saved badges and duplicate imports.
        scheduleSaveOrReport()
    }

    func acknowledgeUncertain(_ id: UUID) {
        guard let index = journal.jobs.firstIndex(where: { $0.id == id }), journal.jobs[index].stage == .uncertain else { return }
        journal.jobs[index].stage = .failed
        journal.jobs[index].error = "Photos was checked manually. Retry only if this item is absent."
        scheduleSaveOrReport()
    }

    func clearMessage() {
        message = nil
    }

    func sceneActivityChanged(active: Bool) {
        foregroundAvailable = active
        guard active else { return }
        let waiting = foregroundWaiters.values
        foregroundWaiters.removeAll()
        for waiter in waiting {
            waiter.resume()
        }
        recoverInterruptedDownloads()
        reconcileDownloadOrigins()
    }

    func recoverInterruptedDownloads() {
        guard ready, networkAvailable else { return }
        for index in journal.jobs.indices where journal.jobs[index].stage == .waiting && journal.jobs[index].id != runningID {
            journal.jobs[index].stage = .queued
            journal.jobs[index].finishedAt = nil
        }
        scheduleSaveOrReport()
        _ = scheduleTransfers()
        pump()
    }

    func networkAvailabilityChanged(available: Bool) {
        guard networkAvailable != available else { return }
        networkAvailable = available
        guard ready else { return }
        if available {
            reconcileDownloadOrigins()
            recoverInterruptedDownloads()
        } else {
            for index in journal.jobs.indices where journal.jobs[index].stage == .downloading {
                journal.jobs[index].stage = .waiting
                journal.jobs[index].error = nil
            }
            scheduleSaveOrReport()
        }
    }

    private func scheduleRecovery() {
        guard recovery == nil, journal.jobs.contains(where: { $0.stage == .waiting && $0.id != runningID }) else { return }
        let owner = generation
        recovery = Task {
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard generation == owner else { return }
            recovery = nil
            recoverInterruptedDownloads()
        }
    }

    private func waitForForeground() async throws {
        try Task.checkCancellation()
        guard photos is MediaPhotosWriter, !foregroundAvailable else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { foregroundWaiters[id] = $0 }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.foregroundWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
            }
        }
        try Task.checkCancellation()
    }

    func reconcile() async {
        guard ready, scope != nil else { return }
        observePhotosIfAuthorized()
        let owner = generation
        let receipts = journal.receipts
        let verified = await photos.verifiedKeys(receipts)
        guard generation == owner,
              Set(receipts.map(\.photosID)) == Set(journal.receipts.map(\.photosID)) else { return }
        verifiedReceiptKeys = verified.verified
        deletedReceiptKeys = verified.deleted
        savedAssetRevisions = Set(receipts.filter { verified.verified.contains($0.key) }.map { "\($0.assetID)|\($0.revision.timeIntervalSince1970)" })
    }

    private func observePhotosIfAuthorized() {
        guard !observingPhotos, photos is MediaPhotosWriter,
              PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { return }
        PHPhotoLibrary.shared().register(self)
        observingPhotos = true
    }

    private func writeSnapshot() -> Task<Void, Error> {
        guard let scope else { return Task { throw CancellationError() } }
        let snapshot = journal
        let previous = writing
        let store = store
        let next = Task {
            _ = try? await previous?.value
            try await store.saveMediaExports(snapshot, scope: scope)
        }
        writing = next
        return next
    }

    private func persist() async throws {
        try await writeSnapshot().value
    }

    private func scheduleSaveOrReport() {
        let owner = generation
        let pending = writeSnapshot()
        Task {
            do { try await pending.value }
            catch {
                if generation == owner {
                    message = "Download history could not be saved: \(error.localizedDescription)"
                }
            }
        }
    }

    private func saveOrReport() async {
        let owner = generation
        do { try await persist() }
        catch {
            guard generation == owner else { return }
            message = "Download history could not be saved: \(error.localizedDescription)"
            Self.logger.error("Export journal failed code=\((error as NSError).code) detail=\(error.localizedDescription, privacy: .private)")
        }
    }

    private func pump() {
        guard ready, worker == nil, let job = journal.jobs.last(where: { [.queued, .downloading, .awaitingPhotos].contains($0.stage) }), let scope, let media else { return }
        let owner = generation
        runningID = job.id
        worker = Task {
            await run(job, scope: scope, media: media, owner: owner)
            guard generation == owner else { return }
            worker = nil
            runningID = nil
            pump()
            scheduleRecovery()
        }
    }

    private func scheduleTransfers() -> Task<Void, Never> {
        let previous = submission
        let owner = generation
        let next = Task {
            await previous?.value
            guard generation == owner, !Task.isCancelled, photos is MediaPhotosWriter,
                  PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized,
                  let media else { return }
            do {
                let transferOwner = try await media.exportTransferOwner(using: transfers)
                guard generation == owner, !Task.isCancelled else { return }
                for job in journal.jobs.reversed() where job.tier.canSaveToPhotos && [.queued, .preparing, .downloading, .awaitingPhotos].contains(job.stage) {
                    var components: [(assetID: String, tier: MediaExportTier, name: String)] = [(job.assetID, job.tier, "media")]
                    if let motion = job.motionID {
                        components.append((motion, .original, "motion"))
                    }
                    for component in components {
                        if let data = await media.exportCachedData(assetID: component.assetID, revision: job.revision, tier: component.tier),
                           component.tier != .full || MediaExportFiles.isFullSize(data, width: job.metadata.width, height: job.metadata.height)
                        {
                            continue
                        }
                        guard generation == owner, !Task.isCancelled,
                              journal.jobs.contains(where: { $0.id == job.id && $0.transferAttempt == job.transferAttempt && $0.stage.isActive && $0.stage != .saving }) else { break }
                        guard let url = media.downloadURL(assetID: component.assetID, derivative: component.tier.derivative, endpoint: transferOwner.endpoint) else { continue }
                        try await transfers.enqueueExport(url: url, operationID: job.id,
                                                          component: "\((job.transferAttempt ?? job.id).uuidString)|\(component.name)", owner: transferOwner)
                        if generation != owner || Task.isCancelled || !journal.jobs.contains(where: { $0.id == job.id && $0.transferAttempt == job.transferAttempt && $0.stage.isActive }) {
                            if !journal.jobs.contains(where: { $0.id == job.id && $0.stage == .paused }) {
                                await transfers.finishExport(operationID: job.id, namespace: transferOwner.namespace, attemptID: job.transferAttempt ?? job.id)
                            }
                            return
                        }
                    }
                }
                guard generation == owner, !Task.isCancelled else { return }
                await transfers.startExports()
            } catch {
                // The serial importer exposes connection/preparation failures;
                // lack of a route must not block cached saves or lose the queue.
                Self.logger.notice("Export submission deferred code=\((error as NSError).code)")
            }
        }
        submission = next
        return next
    }

    private func applyTransferUpdate(_ update: LibraryTransferQueue.ExportUpdate, owner: UUID) {
        guard generation == owner, let index = journal.jobs.firstIndex(where: { $0.id == update.operationID }),
              update.attemptID == (journal.jobs[index].transferAttempt ?? journal.jobs[index].id),
              [.queued, .downloading, .waiting, .awaitingPhotos].contains(journal.jobs[index].stage) else { return }
        journal.jobs[index].received = update.received
        journal.jobs[index].expected = update.expected
        if let code = update.errorCode {
            let recoverable = LibraryTransferJournal.Job.isRecoverable(code)
            journal.jobs[index].stage = recoverable ? .waiting : .failed
            journal.jobs[index].error = URLError(URLError.Code(rawValue: code)).localizedDescription
            journal.jobs[index].finishedAt = recoverable ? nil : Date()
            scheduleSaveOrReport()
        } else if update.complete {
            journal.jobs[index].stage = .awaitingPhotos
            scheduleSaveOrReport()
        } else if update.started {
            journal.jobs[index].stage = networkAvailable ? .downloading : .waiting
            journal.jobs[index].error = nil
        }
    }

    private func transition(_ id: UUID, to stage: MediaExportStage, owner: UUID) async throws {
        try Task.checkCancellation()
        guard generation == owner, let index = journal.jobs.firstIndex(where: { $0.id == id }),
              journal.jobs[index].stage != .cancelled, journal.jobs[index].stage != .paused else { throw CancellationError() }
        journal.jobs[index].stage = stage == .downloading && !networkAvailable ? .waiting : stage
        try await persist()
    }

    private func run(_ initial: MediaExportJob, scope: MediaAccountScope, media: MediaLibraryController, owner: UUID) async {
        var job = initial
        var directory: URL?
        var committing = false
        var savedInPhotos = false
        do {
            guard job.tier.canSaveToPhotos else { throw MediaExportFailure.originalsOnly }
            try await transition(job.id, to: .preparing, owner: owner)
            if photos is MediaPhotosWriter, PHPhotoLibrary.authorizationStatus(for: .readWrite) != .authorized,
               !permissionIntents.contains(job.id)
            {
                throw MediaExportFailure.message("Photos access is needed to resume this save. Tap Retry to allow access.")
            }
            try await waitForForeground()
            try await photos.authorize()
            permissionIntents.remove(job.id)
            observePhotosIfAuthorized()
            try Task.checkCancellation()
            guard generation == owner else { throw CancellationError() }
            let album = try await photos.album(savedID: journal.albumID)
            guard generation == owner else { throw CancellationError() }
            journal.albumID = album
            await scheduleTransfers().value
            guard generation == owner else { throw CancellationError() }
            if let reader = detailReader {
                if let detail = await reader.cachedAssetDetail(id: job.assetID) {
                    job.metadata = .init(assetID: job.assetID, detail: detail)
                } else if media.activeAPIURL != nil {
                    do { job.metadata = try await .init(assetID: job.assetID, detail: reader.assetDetail(id: job.assetID)) }
                    catch {
                        try Task.checkCancellation()
                        Self.logger.notice("Export job=\(job.id.uuidString, privacy: .public) using available metadata after detail lookup failure")
                    }
                }
            }
            guard generation == owner else { throw CancellationError() }
            if let index = journal.jobs.firstIndex(where: { $0.id == job.id }) {
                journal.jobs[index].metadata = job.metadata
            }
            directory = try await files.directory(namespace: scope.cacheNamespace, job: job.id)
            let root = directory!
            let input = try await resolve(job, assetID: job.assetID, tier: job.tier, name: "media", root: root, media: media, owner: owner)
            try await transition(job.id, to: .preparing, owner: owner)
            let file: URL
            if job.video {
                let asset = AVURLAsset(url: input)
                let tracks = try await asset.loadTracks(withMediaType: .video)
                guard !tracks.isEmpty else { throw MediaExportFailure.message("The playback response is not a complete video file. Choose Original instead.") }
                file = try await files.prepareVideo(input, job: job)
            } else {
                file = try await files.prepareImage(input, job: job)
            }
            var motion: URL?
            if let motionID = job.motionID {
                motion = try await resolve(job, assetID: motionID, tier: .original, name: "motion", root: root, media: media, owner: owner)
                try await photos.validateLivePhoto(still: file, motion: motion!)
            }
            let finalBytes = await files.byteCount([file] + (motion.map { [$0] } ?? []))
            guard generation == owner else { throw CancellationError() }
            if let index = journal.jobs.firstIndex(where: { $0.id == job.id }) {
                journal.jobs[index].received = finalBytes
                journal.jobs[index].expected = finalBytes
            }
            try await transition(job.id, to: .awaitingPhotos, owner: owner)
            try await waitForForeground()
            try Task.checkCancellation()
            guard generation == owner else { throw CancellationError() }
            var downloadOrigin: MediaDownloadOrigin?
            var importFile = file
            if photos is MediaPhotosWriter {
                guard let client = media.management.client, client.supportsDownloadOrigins,
                      media.scope == scope, let assetID = UUID(uuidString: job.assetID),
                      let accountID = UUID(uuidString: scope.userID) else { throw MediaExportFailure.connectionRequired }
                let remote = try await client.localMediaAsset(job.assetID)
                guard generation == owner, media.scope == scope, remote.ownerId == accountID,
                      remote.isTrashed == false, remote.isOffline == false,
                      let checksum = remote.checksum else { throw LibraryWriteError.malformedResponse }
                let primaryDigest = try await Self.downloadDigest(file)
                let motionDigest: String? = if let motion {
                    try await Self.downloadDigest(motion)
                } else {
                    nil
                }
                var origin = MediaDownloadOrigin(version: 1, importID: job.id, assetID: assetID, ownerID: accountID,
                                                 remoteRevision: remote.updatedAt ?? job.revision, serverChecksum: checksum, representationChecksum: primaryDigest,
                                                 motionChecksum: motionDigest, tier: job.tier, video: job.video, metadata: nil)
                if let motionID = job.motionID, let id = UUID(uuidString: motionID) {
                    let remoteMotion = try await client.localMediaAsset(motionID)
                    guard remote.livePhotoVideoId == id, remoteMotion.ownerId == accountID,
                          remoteMotion.type == "VIDEO", remoteMotion.isTrashed == false, remoteMotion.isOffline == false,
                          let digest = remoteMotion.checksum else { throw LibraryWriteError.malformedResponse }
                    origin.motionAssetID = id
                    origin.serverMotionChecksum = digest
                }
                try origin.validate()
                // This ACK precedes Photos creation, hence also precedes iCloud delivery to another device.
                try await client.recordDownloadOrigin(origin)
                guard generation == owner, media.scope == scope else { throw CancellationError() }
                downloadOrigin = origin
                let marked = file.deletingLastPathComponent().appendingPathComponent(origin.filenamePrefix + file.lastPathComponent)
                try await files.copyForProvenance(file, to: marked)
                importFile = marked
            }
            try await transition(job.id, to: .saving, owner: owner)
            try Task.checkCancellation()
            guard generation == owner, media.scope == scope else { throw CancellationError() }
            committing = true
            var savedReceipt = try await photos.save(job: job, file: importFile, motion: motion, albumID: album)
            // 只有任务创建时已知的来源可进入回执；恢复的旧nil保持nil，不能因新代码执行便声称已编辑。
            savedReceipt.sourceMode = job.sourceMode
            let receipt = savedReceipt
            savedInPhotos = true
            // Even if the user signed out while Photos was committing, finish
            // the receipt for the old scope without publishing into the new UI.
            if self.scope == scope, ready, let index = journal.jobs.firstIndex(where: { $0.id == job.id }) {
                journal.receipts.removeAll { $0.key == receipt.key }
                journal.receipts.append(receipt)
                journal.jobs[index].stage = .completed
                journal.jobs[index].metadata = job.metadata
                journal.jobs[index].exportedFilename = file.lastPathComponent
                journal.jobs[index].finishedAt = Date()
                verifiedReceiptKeys.insert(receipt.key)
                savedAssetRevisions.insert("\(receipt.assetID)|\(receipt.revision.timeIntervalSince1970)")
            }
            let previous = writing
            let store = store
            let completedJobID = job.id
            let filename = file.lastPathComponent
            let downloadedBinding = downloadOrigin.map { MediaDownloadBinding(origin: $0, photosID: receipt.photosID, modifiedAt: nil, kind: nil, cloudPublished: false) }
            let record = Task {
                _ = try? await previous?.value
                try await store.recordMediaReceipt(receipt, jobID: completedJobID, filename: filename, byteCount: finalBytes, scope: scope, downloadBinding: downloadedBinding)
            }
            writing = record
            try await record.value
            if let binding = downloadedBinding {
                let origin = binding.origin
                if generation == owner {
                    downloadBindings.removeAll { $0.origin.importID == origin.importID }
                    downloadBindings.append(binding)
                    reconcileDownloadOrigins()
                }
            }
            await transfers.finishExport(operationID: job.id, namespace: scope.cacheNamespace)
            if generation == owner {
                message = nil
            }
            Self.logger.info("Export job=\(job.id.uuidString, privacy: .public) saved tier=\(job.tier.rawValue, privacy: .public) live=\(job.motionID != nil) bytes=\(finalBytes) elapsedMs=\(Int(Date().timeIntervalSince(job.startedAt) * 1000))")
        } catch {
            if case MediaExportFailure.photosRejected = error {
                committing = false
            }
            if generation == owner, let index = journal.jobs.firstIndex(where: { $0.id == job.id }),
               journal.jobs[index].stage != .paused, journal.jobs[index].stage != .cancelled
            {
                let cancelled = error is CancellationError || (error as NSError).code == NSURLErrorCancelled
                let code = (error as NSError).code
                var offline = LibraryTransferJournal.Job.isRecoverable(code) && !cancelled
                if case let LibraryWriteError.http(status) = error, status == 408 || status == 429 || (500 ... 599).contains(status) {
                    offline = true
                }
                if case MediaExportFailure.connectionRequired = error {
                    offline = true
                }
                journal.jobs[index].stage = committing ? .uncertain : (cancelled ? .cancelled : (offline ? .waiting : .failed))
                journal.jobs[index].error = committing
                    ? (savedInPhotos ? "Saved to Photos, but the history could not be recorded. Avoid saving again. " : "Photos may have saved this item. Check the Remmich album before saving again. ") + error.localizedDescription
                    : (cancelled ? nil : error.localizedDescription)
                journal.jobs[index].finishedAt = offline && !committing ? nil : Date()
                await saveOrReport()
            }
            if error is CancellationError || (error as NSError).code == NSURLErrorCancelled {
                Self.logger.info("Export job=\(job.id.uuidString, privacy: .public) stopped savedInPhotos=\(savedInPhotos)")
            } else {
                Self.logger.error("Export job=\(job.id.uuidString, privacy: .public) failed code=\((error as NSError).code) detail=\(error.localizedDescription, privacy: .private)")
            }
        }
        if let directory {
            await files.remove(directory)
        }
    }

    private func resolve(_ job: MediaExportJob, assetID: String, tier: MediaExportTier, name: String,
                         root: URL, media: MediaLibraryController, owner: UUID, tracked: Bool = true,
                         progress: @escaping @MainActor @Sendable (Int64, Int64) -> Void = { _, _ in }) async throws -> URL
    {
        guard generation == owner else { throw CancellationError() }
        if let data = await media.exportCachedData(assetID: assetID, revision: job.revision, tier: tier),
           tier != .full || MediaExportFiles.isFullSize(data, width: job.metadata.width, height: job.metadata.height)
        {
            try Task.checkCancellation()
            guard generation == owner else { throw CancellationError() }
            return try await files.stage(data: data, directory: root, name: "\(name).data")
        }
        let transferOwner = try await media.exportTransferOwner(using: transfers)
        guard generation == owner,
              let url = media.downloadURL(assetID: assetID, derivative: tier.derivative, endpoint: transferOwner.endpoint) else { throw CancellationError() }
        if tracked {
            try await transition(job.id, to: .downloading, owner: owner)
        }
        let downloaded = try await transfers.exportFile(url: url, operationID: job.id,
                                                        component: "\((job.transferAttempt ?? job.id).uuidString)|\(name)", owner: transferOwner)
        { received, total in
            Task { @MainActor in progress(received, total) }
        }
        guard 200 ..< 300 ~= downloaded.response.statusCode else {
            await transfers.finishExport(operationID: job.id, namespace: transferOwner.namespace)
            throw MediaDownloadService.DownloadError.httpStatus(downloaded.response.statusCode)
        }
        if job.video, downloaded.response.mimeType?.contains("mpegurl") == true || downloaded.response.mimeType?.contains("dash+xml") == true {
            throw MediaExportFailure.message("This playback source is a streaming playlist. Choose Original to save a complete video.")
        }
        if tier == .full, let finalURL = downloaded.response.url,
           URLComponents(url: finalURL, resolvingAgainstBaseURL: false)?.queryItems?.contains(where: { $0.name == "size" && $0.value == "preview" }) == true
        {
            throw MediaExportFailure.message("Full quality is not available on this server. Choose Preview instead.")
        }
        try Task.checkCancellation()
        guard generation == owner else { throw CancellationError() }
        let mimeExtension = downloaded.response.mimeType.flatMap { mime -> String? in
            guard let type = UTType(mimeType: mime), type.conforms(to: .image) || type.conforms(to: .audiovisualContent) else { return nil }
            return type.preferredFilenameExtension
        }
        let suggestedExtension = ((downloaded.response.suggestedFilename ?? "") as NSString).pathExtension
        let ext = mimeExtension ?? (suggestedExtension.isEmpty
            ? (job.video || name == "motion" ? "mov" : (job.metadata.filename as NSString).pathExtension)
            : suggestedExtension)
        return try await files.copy(downloaded.fileURL, directory: root, name: "\(name).\(ext.isEmpty ? "data" : ext)")
    }
}

extension MediaExportController: PHPhotoLibraryChangeObserver {
    nonisolated func photoLibraryDidChange(_: PHChange) {
        Task { @MainActor [weak self] in
            await self?.reconcile()
            self?.reconcileDownloadOrigins()
        }
    }
}
