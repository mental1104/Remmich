import Foundation
import OSLog
#if canImport(UIKit)
    import UIKit
#endif

actor LibraryTransferQueue {
    static let shared = LibraryTransferQueue()
    nonisolated static let sessionIdentifier = "io.github.ender-wang.Remmich.library-transfers"
    nonisolated static let exportSessionIdentifier = "io.github.ender-wang.Remmich.export-transfers"
    static let exports = LibraryTransferQueue(
        rootURL: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "RemmichExportTransfers", directoryHint: .isDirectory),
        sessionIdentifier: exportSessionIdentifier
    )
    private static let httpConnectionsPerHost = 6
    nonisolated static let cacheLookAheadAssets = 128
    nonisolated static let placeLookAhead = 32
    private static let maximumNativeTasks = 256
    private static let logger = Logger(subsystem: "io.github.ender-wang.Remmich", category: "LibraryTransfers")

    @MainActor
    static func diagnosticContext() -> String {
        let timestamp = Date().ISO8601Format(.init(includingFractionalSeconds: true))
        #if canImport(UIKit)
            let state = switch UIApplication.shared.applicationState {
            case .active: "foreground"
            case .background: "background"
            case .inactive: "inactive"
            @unknown default: "unknown"
            }
        #else
            let state = "unavailable"
        #endif
        return "timestamp=\(timestamp) appState=\(state)"
    }

    struct Response: Sendable {
        let data: Data
        let response: HTTPURLResponse
    }

    struct FileResponse: Sendable {
        let fileURL: URL
        let response: HTTPURLResponse
    }

    struct ExportUpdate: Sendable {
        let operationID: UUID
        let attemptID: UUID
        let received: Int64
        let expected: Int64
        let started: Bool
        let complete: Bool
        let errorCode: Int?
    }

    private let rootURL: URL
    private let journalURL: URL
    private let nativeSessionIdentifier: String
    private let nativeTasksProvider: (@Sendable () async -> [URLSessionTask])?
    private var journal: LibraryTransferJournal
    private var authorization: String?
    private var nativeTasks: [UUID: URLSessionTask] = [:]
    private var waiters: [UUID: [UUID: CheckedContinuation<Response, Error>]] = [:]
    private var fileWaiters: [UUID: CheckedContinuation<FileResponse, Error>] = [:]
    private var fileWaiterIDs: [UUID: UUID] = [:]
    private var progressHandlers: [UUID: @Sendable (Int64, Int64) -> Void] = [:]
    private var exportHandler: (@Sendable (ExportUpdate) -> Void)?
    private var exportBytes: [UUID: (received: Int64, expected: Int64)] = [:]
    private var exportRetry: Task<Void, Never>?
    private var startupTask: Task<Void, Never>?
    private var configurationRevision: UInt64 = 0
    private var configuringOwner: LibraryTransferOwner?
    private var eventsCompletion: (@Sendable () async -> Void)?
    private var responseHandler: (@Sendable () async -> Void)?
    private var cacheResourcesAllowed = true
    #if DEBUG
        private var lastDiagnosticAt = Date.distantPast
        private var submittedTotal = 0
        private var receivedTotal = 0
    #endif
    private var deliveryRevision: UInt64
    private var importRevision: UInt64 = 0
    private var deliveryWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var transport: LibraryTransferTransport = .background
    private var executionModeRequest: UInt64 = 0
    private lazy var delegate = LibraryTransferDelegate(rootURL: rootURL, queue: self)
    private lazy var callbacks: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return queue
    }()

    private lazy var session = makeSession(transport: .background)
    private lazy var foregroundSession = makeSession(transport: .foreground)

    private var nativeCapacity: Int {
        nativeSessionIdentifier == Self.exportSessionIdentifier ? 1 : Self.maximumNativeTasks
    }

    private func makeSession(transport: LibraryTransferTransport) -> URLSession {
        let configuration = transport == .background
            ? URLSessionConfiguration.background(withIdentifier: nativeSessionIdentifier)
            : URLSessionConfiguration.default
        configuration.sessionSendsLaunchEvents = transport == .background
        configuration.isDiscretionary = false
        configuration.waitsForConnectivity = true
        configuration.httpMaximumConnectionsPerHost = Self.httpConnectionsPerHost
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let timestamp = Date().ISO8601Format(.init(includingFractionalSeconds: true))
        let connections = configuration.httpMaximumConnectionsPerHost
        let lookAhead = Self.cacheLookAheadAssets
        let maximumTasks = nativeCapacity
        let purpose = nativeSessionIdentifier == Self.exportSessionIdentifier ? "export" : "library"
        Self.logger.info("Library transfer session configured timestamp=\(timestamp, privacy: .public) purpose=\(purpose, privacy: .public) transport=\(transport.rawValue, privacy: .public) maxConnectionsPerHost=\(connections) lookAheadAssets=\(lookAhead) maxNativeTasks=\(maximumTasks)")
        return URLSession(configuration: configuration, delegate: delegate, delegateQueue: callbacks)
    }

    init(rootURL: URL? = nil, nativeTasksProvider: (@Sendable () async -> [URLSessionTask])? = nil,
         sessionIdentifier: String = LibraryTransferQueue.sessionIdentifier)
    {
        self.nativeTasksProvider = nativeTasksProvider
        nativeSessionIdentifier = sessionIdentifier
        let root = rootURL ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "RemmichLibraryTransfers", directoryHint: .isDirectory)
        self.rootURL = root
        journalURL = root.appending(path: "journal.json")
        do {
            journal = try LibraryTransferJournal.load(from: journalURL)
        } catch {
            // Unknown native tasks will be cancelled during reconciliation. Never
            // infer account ownership from an unrecognized or corrupt journal.
            journal = .init()
            Self.logger.error("Transfer journal could not be restored")
        }
        deliveryRevision = UInt64(journal.jobs.count { $0.state == .completed || $0.state == .failed })
    }

    func deliveryState() -> LibraryTransferDelivery? {
        guard let owner = journal.owner else { return nil }
        let ready = journal.jobs.filter { $0.state == .completed }
        let connectionErrors = [URLError.cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
                                .notConnectedToInternet, .timedOut, .dnsLookupFailed].map(\.rawValue)
        let recoveryRequired = ready.contains { $0.kind != .place && ($0.statusCode == 401 || $0.statusCode == 403) }
            || journal.jobs.contains { $0.kind != .place && $0.state == .failed && connectionErrors.contains($0.errorCode ?? 0) }
        let hasPlaceFailures = journal.jobs.contains { $0.kind == .place && $0.state == .failed }
        return .init(owner: owner, revision: deliveryRevision, importRevision: importRevision, hasReadyResponses: !ready.isEmpty || hasPlaceFailures,
                     hasIndexWork: journal.jobs.contains { $0.kind == .index || $0.kind == .albumIndex },
                     requiresRouteValidation: recoveryRequired)
    }

    /// Only authenticated owners may reattach tasks after a cold launch.
    func restoredExportOwner(session: AccountSession) async -> LibraryTransferOwner? {
        await start()
        guard let owner = journal.owner else { return nil }
        guard owner.namespace == MediaAccountScope(session: session).cacheNamespace,
              owner.credentialRevision == LibraryTransferOwner.digest(session.accessToken)
        else {
            invalidate()
            return nil
        }
        guard journal.jobs.contains(where: { $0.kind == .export && ($0.state != .failed || LibraryTransferJournal.Job.isRecoverable($0.errorCode)) }) else { return nil }
        return owner
    }

    /// The response remains in the durable transfer store until the export is
    /// committed or explicitly cancelled. Never read a large video into Data.
    func exportFile(url: URL, operationID: UUID, component: String, owner: LibraryTransferOwner,
                    progress: @escaping @Sendable (Int64, Int64) -> Void) async throws -> FileResponse
    {
        let job = try enqueueExport(url: url, operationID: operationID, component: component, owner: owner)
        if job.state == .failed, !LibraryTransferJournal.Job.isRecoverable(job.errorCode) {
            throw URLError(URLError.Code(rawValue: job.errorCode ?? URLError.badServerResponse.rawValue))
        }
        guard job.state != .paused else { throw CancellationError() }
        if job.state == .completed {
            return try fileResponse(for: job)
        }
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                fileWaiters[job.id] = continuation
                fileWaiterIDs[job.id] = waiterID
                progressHandlers[job.id] = progress
                let bytes = exportProgressBytes(for: job)
                progress(bytes.received, bytes.expected)
                pump()
            }
        } onCancel: {
            Task { await self.detachExportWaiter(jobID: job.id, waiterID: waiterID) }
        }
    }

    private func detachExportWaiter(jobID: UUID, waiterID: UUID) {
        // Resource deletion belongs to explicit Cancel/commit/share cleanup.
        // A delayed callback must never detach a newer resumed consumer.
        guard fileWaiterIDs[jobID] == waiterID else { return }
        fileWaiterIDs[jobID] = nil
        fileWaiters.removeValue(forKey: jobID)?.resume(throwing: CancellationError())
        progressHandlers[jobID] = nil
    }

    func pauseExport(operationID: UUID, namespace: String) async throws {
        guard journal.owner?.namespace == namespace else { return }
        let previous = journal
        let prefix = operationID.uuidString + "|"
        let jobs = journal.jobs.filter { $0.kind == .export && $0.sourceRevision?.hasPrefix(prefix) == true && $0.state != .completed }
        for var job in jobs {
            job.state = .paused
            if let bytes = exportBytes[job.id] {
                job.receivedBytes = bytes.received
                job.expectedBytes = bytes.expected
            }
            // Fence delegate callbacks before cancellation can deliver them.
            job.nativeTaskID = nil
            journal.update(job)
        }
        do { try persist() } catch { journal = previous; throw error }
        for job in jobs {
            resolve(job.id, result: .failure(CancellationError()))
            let task = nativeTasks.removeValue(forKey: job.id) as? URLSessionDownloadTask
            if let task {
                let data: Data? = await withCheckedContinuation { continuation in
                    task.cancel { continuation.resume(returning: $0) }
                }
                guard var current = journal.jobs.first(where: { $0.id == job.id }),
                      current.owner == job.owner, current.state == .paused else { continue }
                current.resumeData = data
                journal.update(current)
                try persist()
            }
        }
        pump()
    }

    func resumeExport(operationID: UUID, namespace: String) throws {
        guard journal.owner?.namespace == namespace else { return }
        let previous = journal
        let prefix = operationID.uuidString + "|"
        for var job in journal.jobs where job.kind == .export && job.sourceRevision?.hasPrefix(prefix) == true && job.state == .paused {
            job.state = .queued
            job.errorCode = nil
            journal.update(job)
        }
        do { try persist() } catch { journal = previous; throw error }
        pump()
    }

    @discardableResult
    func enqueueExport(url: URL, operationID: UUID, component: String, owner: LibraryTransferOwner) throws -> LibraryTransferJournal.Job {
        try Task.checkCancellation()
        guard journal.owner == owner, Self.sameOrigin(url, owner.endpoint) else { throw CancellationError() }
        let identity = operationID.uuidString + "|" + component
        let job = try journal.job(url: url, kind: .export, owner: owner, sourceRevision: identity)
        try persist()
        // The consumer attaches before pumping in exportFile; pre-submission
        // (e.g. Live Photo motion) has no waiter and is retained durably.
        return job
    }

    func setExportHandler(_ handler: @escaping @Sendable (ExportUpdate) -> Void) {
        exportHandler = handler
    }

    /// Called after all components have been persisted. Native downloads keep
    /// advancing independently of foreground-only PhotoKit imports.
    func startExports() {
        pump()
        for job in journal.jobs where job.kind == .export {
            reportExport(job)
        }
    }

    func finishExport(operationID: UUID, namespace: String, attemptID: UUID? = nil) {
        guard journal.owner?.namespace == namespace else { return }
        discard(journal.removeExport(operationID: operationID, attemptID: attemptID))
        try? persist()
    }

    func retainExports(operationIDs: Set<UUID>, namespace: String) {
        guard journal.owner?.namespace == namespace else { return }
        let orphaned = Set(journal.jobs.filter { $0.kind == .export }.compactMap { job in
            job.sourceRevision?.split(separator: "|").first.flatMap { UUID(uuidString: String($0)) }
        }).subtracting(operationIDs)
        for id in orphaned {
            discard(journal.removeExport(operationID: id))
        }
        try? persist()
    }

    func exportProgress(id: UUID, nativeTaskID: Int, attemptID: UUID?, received: Int64, expected: Int64) {
        guard let job = journal.jobs.first(where: { $0.id == id }), job.kind == .export,
              job.accepts(nativeTaskID: nativeTaskID, attemptID: attemptID, transport: .background) else { return }
        exportBytes[id] = (received, expected)
        progressHandlers[id]?(received, expected)
        reportExport(job)
    }

    private func exportProgressBytes(for job: LibraryTransferJournal.Job) -> (received: Int64, expected: Int64) {
        if job.state == .completed {
            return (job.receivedBytes ?? 0, job.receivedBytes ?? 0)
        }
        if let current = exportBytes[job.id] {
            return current
        }
        // A recreated native task starts at 0/unknown until URLSession delivers
        // progress. Keep the persisted checkpoint until that callback arrives.
        if let received = job.receivedBytes {
            return (received, job.expectedBytes ?? 0)
        }
        if let task = nativeTasks[job.id] {
            return (task.countOfBytesReceived, task.countOfBytesExpectedToReceive)
        }
        return (0, 0)
    }

    private func reportExport(_ job: LibraryTransferJournal.Job) {
        guard job.kind == .export, let parts = job.sourceRevision?.split(separator: "|"), parts.count == 3,
              let operationID = UUID(uuidString: String(parts[0])), let attemptID = UUID(uuidString: String(parts[1])) else { return }
        let prefix = operationID.uuidString + "|" + attemptID.uuidString + "|"
        let components = journal.jobs.filter { $0.kind == .export && $0.sourceRevision?.hasPrefix(prefix) == true }
        let bytes = components.map { exportProgressBytes(for: $0) }
        exportHandler?(.init(operationID: operationID, attemptID: attemptID,
                             received: bytes.reduce(0) { $0 + $1.received },
                             expected: bytes.allSatisfy { $0.expected > 0 } ? bytes.reduce(0) { $0 + $1.expected } : 0,
                             started: components.contains { $0.state == .running || $0.state == .completed },
                             complete: components.allSatisfy { $0.state == .completed },
                             errorCode: components.first { $0.state == .failed }?.errorCode))
    }

    /// assets/owner限定当前资产及验证通道，两个ID集合为已存的图/元数据；返回可导入配对及交付游标。
    /// 只接受明确edited=true的缩略图完成体，旧同revision响应不能阻塞或冒充当前配对。
    func readyCacheAssets(_ assets: [LibraryIndexAssetRecord], owner: LibraryTransferOwner,
                          thumbnailIDs: Set<String>, metadataIDs: Set<String>) throws -> (ids: Set<String>, revision: UInt64)
    {
        guard journal.owner == owner, !journal.disabledLanes.contains("cache") else { throw CancellationError() }
        let jobs = Dictionary(grouping: journal.jobs.filter { $0.kind.lane == "cache" }, by: { $0.assetID ?? "" })
        let ready = assets.filter { asset in
            let responses = jobs[asset.id, default: []].filter { $0.sourceRevision == asset.updatedAt.ISO8601Format() }
            func available(_ kind: LibraryTransferKind) -> Bool {
                responses.contains { $0.kind == kind && ($0.state == .completed || $0.state == .failed)
                    && (kind != .thumbnail || ($0.url == LibraryThumbnailCache.displayThumbnailURL(assetID: asset.id, endpoint: owner.endpoint)
                            && $0.thumbnailVersion == LibraryThumbnailCache.displayThumbnailVersion(updatedAt: asset.updatedAt)))
                }
            }
            return (thumbnailIDs.contains(asset.id) || available(.thumbnail))
                && (metadataIDs.contains(asset.id) || available(.metadata))
        }
        return (Set(ready.map(\.id)), deliveryRevision)
    }

    func waitForDelivery(after revision: UInt64, owner: LibraryTransferOwner) async throws {
        try Task.checkCancellation()
        guard journal.owner == owner, !journal.disabledLanes.contains("cache") else { throw CancellationError() }
        guard deliveryRevision == revision else { return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { deliveryWaiters[id] = $0 }
        } onCancel: {
            Task { await self.cancelDeliveryWaiter(id) }
        }
    }

    private func cancelDeliveryWaiter(_ id: UUID) {
        deliveryWaiters.removeValue(forKey: id)?.resume(throwing: CancellationError())
    }

    private func notifyDeliveryWaiters() {
        let pending = deliveryWaiters
        deliveryWaiters.removeAll()
        for waiter in pending.values {
            waiter.resume()
        }
    }

    func start() async {
        if let startupTask {
            await startupTask.value; return
        }
        let task = Task { await self.restoreNativeTasks() }
        startupTask = task
        await task.value
    }

    func setResponseHandler(_ handler: @escaping @Sendable () async -> Void) {
        responseHandler = handler
    }

    func setExecutionMode(_ next: LibraryTransferTransport) async {
        executionModeRequest &+= 1
        let request = executionModeRequest
        await start()
        guard request == executionModeRequest, transport != next else { return }
        let unfinished = Set(nativeTasks.compactMap { id, task in
            task.state == .running || task.state == .suspended ? id : nil
        })
        let previous = journal
        let replaced = journal.handoff(to: next, unfinished: unfinished)
        do { try persist() } catch {
            journal = previous
            Self.logger.error("Library transfer handoff could not be persisted")
            return
        }
        transport = next
        for job in replaced {
            nativeTasks.removeValue(forKey: job.id)?.cancel()
        }
        notifyDeliveryWaiters()
        pump()
        let context = await Self.diagnosticContext()
        let preservedReady = journal.jobs.count { $0.state == .completed }
        Self.logger.info("Library transfer handoff \(context, privacy: .public) transport=\(next.rawValue, privacy: .public) restarted=\(replaced.count) preservedReady=\(preservedReady)")
    }

    private func restoreNativeTasks() async {
        try? FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        var root = rootURL
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? root.setResourceValues(values)
        let knownFiles = Set(journal.jobs.map(\.responseFilename))
        for file in (try? FileManager.default.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: [])) ?? []
            where file.pathExtension == "body" && !knownFiles.contains(file.lastPathComponent)
        {
            try? FileManager.default.removeItem(at: file)
        }
        let tasks: [URLSessionTask] = if let nativeTasksProvider {
            await nativeTasksProvider()
        } else {
            await session.allTasks
        }
        var stalledExportsRetired = 0
        for task in tasks {
            guard let attempt = LibraryTransferAttempt(description: task.taskDescription),
                  let job = journal.jobs.first(where: { $0.id == attempt.jobID }), job.state == .running,
                  job.accepts(nativeTaskID: task.taskIdentifier, attemptID: attempt.attemptID, transport: .background)
            else { task.cancel(); continue }
            if LibraryTransferRestorePolicy.retireZeroByteExport(isExport: job.kind == .export,
                                                                 submittedAt: job.submittedAt,
                                                                 receivedBytes: task.countOfBytesReceived, now: Date())
            {
                var retired = job
                // Revoke callbacks before cancelling the old GET. Photos import/receipts are untouched.
                retired.state = .queued
                retired.nativeTaskID = nil
                retired.attemptID = nil
                retired.resumeData = nil
                journal.update(retired)
                task.cancel()
                stalledExportsRetired += 1
                continue
            }
            nativeTasks[attempt.jobID] = task
        }
        #if DEBUG
            if nativeSessionIdentifier == Self.exportSessionIdentifier {
                let report: [String: Int] = ["restoredTasks": tasks.count, "stalledZeroByteExportsRetired": stalledExportsRetired]
                if let data = try? JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]) {
                    try? data.write(to: URL.documentsDirectory.appending(path: "remmich-export-restoration.json"), options: .atomic)
                }
            }
        #endif
        for var job in journal.jobs where job.state == .running && nativeTasks[job.id] == nil {
            job.state = .queued
            journal.update(job)
        }
        try? persist()
        let queuedCount = journal.jobs.count
        let nativeCount = nativeTasks.count
        Self.logger.info("Background transfers restored queued=\(queuedCount) native=\(nativeCount)")
    }

    func configure(session: AccountSession, endpoint: URL, cacheAllowed: Bool = true) async throws {
        configurationRevision &+= 1
        let revision = configurationRevision
        let owner = LibraryTransferOwner(session: session, endpoint: endpoint)
        configuringOwner = owner
        defer {
            if configurationRevision == revision {
                configuringOwner = nil
            }
        }
        await start()
        guard !Task.isCancelled, configurationRevision == revision else { throw CancellationError() }
        let removed = journal.activate(owner)
        discard(removed)
        authorization = session.accessToken
        cacheResourcesAllowed = cacheAllowed
        try persist()
        if !cacheAllowed {
            resourceConditionsChanged(allowed: false)
        }
        for (id, task) in nativeTasks where task.state == .suspended {
            guard let job = journal.jobs.first(where: { $0.id == id }), job.owner == owner,
                  job.state == .running,
                  !journal.disabledLanes.contains(job.kind.lane), !Self.isCacheWork(job.kind) || cacheAllowed else { continue }
            task.resume()
        }
        pump()
    }

    func setEnabled(_ enabled: Bool, lane: String, namespace: String? = nil) {
        guard let owner = journal.owner, namespace == nil || owner.namespace == namespace else { return }
        discard(journal.setEnabled(enabled, lane: lane))
        if lane == "cache" {
            discard(journal.setEnabled(enabled, lane: "places"))
        }
        try? persist()
        pump()
    }

    /// Independent asset controls leave queued place downloads and receipts intact.
    func setAssetCacheEnabled(_ enabled: Bool, namespace: String) {
        guard journal.owner?.namespace == namespace else { return }
        discard(journal.setEnabled(enabled, lane: "cache"))
        try? persist()
        pump()
    }

    func invalidate(namespace: String? = nil, lane: String? = nil) {
        if lane == nil, namespace == nil || configuringOwner?.namespace == namespace {
            configurationRevision &+= 1
            configuringOwner = nil
        }
        guard namespace == nil || journal.owner?.namespace == namespace else { return }
        discard(journal.remove(lane: lane))
        if lane == nil {
            authorization = nil
        }
        try? persist()
    }

    func finishIndexPass(namespace: String) {
        guard journal.owner?.namespace == namespace else { return }
        discard(journal.remove(lane: "index"), committed: true)
        try? persist()
    }

    /// 伙伴查询作用域证书之前必须持久退休旧index GET；原finishIndexPass的best-effort写盘不能充当崩溃恢复证明。
    /// 只动当前namespace的index lane，I/O失败抛错阻止新证书/accept，不影响cache、导出或相簿任务。
    func retirePartnerTimelineIndexPass(namespace: String) throws {
        guard journal.owner?.namespace == namespace else { throw CancellationError() }
        discard(journal.remove(lane: "index"), committed: true)
        try persist()
    }

    func finishAlbumIndexPass(namespace: String) {
        guard journal.owner?.namespace == namespace else { return }
        discard(journal.removeFinishedAlbums(), committed: true)
        try? persist()
    }

    func beginIndexRun(namespace: String) {
        guard journal.owner?.namespace == namespace else { return }
        discard(journal.beginIndexRun())
        try? persist()
    }

    func finishCacheAsset(_ assetID: String, namespace: String) {
        guard journal.owner?.namespace == namespace else { return }
        discard(journal.remove(lane: "cache", assetID: assetID), committed: true)
        try? persist()
    }

    func finishCachePass(namespace: String) {
        guard journal.owner?.namespace == namespace else { return }
        discard(journal.remove(lane: "cache"), committed: true)
        try? persist()
    }

    /// assets只取有界窗口，scope/endpoint为验证通道，两个ID集合避免重复预取已完成的图/元数据。
    /// 持久化明确edited展示请求，必要时取消旧语义cache对；不改原片导出或账号/队列生命周期。
    func prefetchCache(
        _ assets: [LibraryIndexAssetRecord], scope: MediaAccountScope, endpoint: URL,
        thumbnailIDs: Set<String>, metadataIDs: Set<String>
    ) {
        guard let owner = journal.owner, owner.namespace == scope.cacheNamespace, owner.endpoint == endpoint,
              !journal.disabledLanes.contains("cache"), authorization != nil else { return }
        for asset in assets.prefix(Self.cacheLookAheadAssets) {
            let revision = asset.updatedAt.ISO8601Format()
            let thumbnailVersion = LibraryThumbnailCache.displayThumbnailVersion(updatedAt: asset.updatedAt)
            discard(journal.discardStaleCacheAsset(asset.id, revision: revision))
            let thumbnailURL = LibraryThumbnailCache.displayThumbnailURL(assetID: asset.id, endpoint: endpoint)
            // 冷启动旧队列可能包含同源版本的未编辑缩略图；丢弃该资产旧cache对，防止旧完成体被当作已准备展示。
            if journal.jobs.contains(where: { $0.kind == .thumbnail && $0.assetID == asset.id
                    && ($0.url != thumbnailURL || $0.thumbnailVersion != thumbnailVersion)
            }) {
                discard(journal.remove(lane: "cache", assetID: asset.id))
            }
            if !thumbnailIDs.contains(asset.id), let url = thumbnailURL {
                _ = try? journal.job(url: url, kind: .thumbnail, owner: owner, sourceRevision: revision, thumbnailVersion: thumbnailVersion)
            }
            if !metadataIDs.contains(asset.id) {
                _ = try? journal.job(url: endpoint.appending(path: "assets/\(asset.id)"), kind: .metadata, owner: owner, sourceRevision: revision)
            }
        }
        do { try persist(); pump() } catch { Self.logger.error("Transfer look-ahead could not be persisted") }
    }

    func configurePlaces(scope: MediaAccountScope, preferences: MapsPlacesPreferences, reset: Bool) throws {
        guard journal.owner?.namespace == scope.cacheNamespace else { return }
        let previous = journal
        let removed = try journal.configurePlaces(preferences, reset: reset)
        do { try persist() } catch { journal = previous; throw error }
        discard(removed)
    }

    func prefetchPlaces(_ keys: [PlaceCacheKey], scope: MediaAccountScope) throws {
        try Task.checkCancellation()
        guard let owner = journal.owner, owner.namespace == scope.cacheNamespace,
              !journal.disabledLanes.contains("places"), cacheResourcesAllowed else { throw CancellationError() }
        let window = Array(keys.prefix(Self.placeLookAhead))
        for key in window {
            try validatePlace(key, scope: scope)
        }
        let previous = journal
        let removed = journal.retainPlaceLookups(Set(window.map(\.id)))
        do {
            for key in window {
                let request = PhotonPlaceClient.request(key.coordinate, endpoint: key.endpoint, language: key.language)
                _ = try journal.job(url: request.url!, kind: .place, owner: owner, sourceRevision: key.id)
            }
            try persist()
        } catch {
            journal = previous
            throw error
        }
        discard(removed)
        pump()
    }

    func placeData(for request: URLRequest, key: PlaceCacheKey, scope: MediaAccountScope) async throws -> Response {
        try Task.checkCancellation()
        try validatePlace(key, scope: scope)
        guard let owner = journal.owner, let url = request.url,
              request.httpMethod == nil || request.httpMethod == "GET", request.httpBody == nil,
              Self.sameOrigin(url, key.endpoint), url.path == key.endpoint.appending(path: "reverse").path
        else { throw CancellationError() }
        let job = try journal.job(url: url, kind: .place, owner: owner, sourceRevision: key.id)
        try persist()
        return try await waitForResponse(job)
    }

    func finishPlaceLookup(_ key: PlaceCacheKey, scope: MediaAccountScope) throws {
        guard journal.owner?.namespace == scope.cacheNamespace else { return }
        let previous = journal
        let removed = journal.removePlaceLookup(key)
        do { try persist() } catch { journal = previous; throw error }
        discard(removed, committed: true)
    }

    func placeCacheActivity(scope: MediaAccountScope, key: PlaceCacheKey?) -> PlaceCacheTransferActivity {
        // These intervals include OS scheduling/delivery wait until app receipt;
        // they measure outstanding cache work, not wire latency or CPU time.
        guard journal.owner?.namespace == scope.cacheNamespace else { return .init() }
        var activity = PlaceCacheTransferActivity()
        for job in journal.jobs where job.kind == .place && (key == nil || job.sourceRevision == key?.id) {
            guard let start = job.submittedAt else { continue }
            if job.state == .running {
                activity.runningSince.append(start)
            } else if let end = job.completedAt {
                activity.completed.append(DateInterval(start: start, end: max(start, end)))
            }
        }
        return activity
    }

    private func validatePlace(_ key: PlaceCacheKey, scope: MediaAccountScope) throws {
        guard journal.owner?.namespace == scope.cacheNamespace,
              let endpoint = journal.placeEndpoint, !PlaceCacheKey.isPublicService(key.endpoint),
              key.version == PlaceCacheKey.selectionVersion,
              try PlaceCacheKey(endpoint: endpoint, coordinate: key.coordinate, language: key.language) == key
        else { throw CancellationError() }
    }

    func data(for request: URLRequest, kind: LibraryTransferKind, owner: LibraryTransferOwner) async throws -> Response {
        try Task.checkCancellation()
        guard kind != .place, request.httpMethod == nil || request.httpMethod == "GET", request.httpBody == nil,
              let url = request.url, Self.sameOrigin(url, owner.endpoint), journal.owner == owner
        else { throw CancellationError() }
        journal.requeueFailures()
        let job = try journal.job(url: url, kind: kind, owner: owner)
        try persist()
        return try await waitForResponse(job)
    }

    private func waitForResponse(_ job: LibraryTransferJournal.Job) async throws -> Response {
        if job.state == .completed {
            return try response(for: job)
        }
        if job.state == .failed {
            throw URLError(URLError.Code(rawValue: job.errorCode ?? URLError.badServerResponse.rawValue))
        }
        let waiter = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                waiters[job.id, default: [:]][waiter] = continuation
                pump()
            }
        } onCancel: {
            // Suspension cancels the Swift waiter, not the OS-owned transfer.
            Task { await self.detach(waiter: waiter, jobID: job.id) }
        }
    }

    /// request/scope/endpoint/accessToken必须属于当前只读GET通道，updatedAt固定本次下载的精确展示版本。
    /// 返回同版本持久响应；先淘汰未知或旧版本cache对，不把旧body写到新版本文件名。
    func thumbnailData(for request: URLRequest, scope: MediaAccountScope, endpoint: URL, accessToken: String,
                       updatedAt: Date) async throws -> Response
    {
        try Task.checkCancellation()
        guard let owner = journal.owner, owner.namespace == scope.cacheNamespace, owner.endpoint == endpoint,
              owner.credentialRevision == LibraryTransferOwner.digest(accessToken),
              request.httpMethod == nil || request.httpMethod == "GET", request.httpBody == nil,
              let url = request.url, Self.sameOrigin(url, endpoint) else { throw CancellationError() }
        let components = url.pathComponents
        guard let index = components.firstIndex(of: "assets"), components.indices.contains(index + 1) else { throw CancellationError() }
        let assetID = components[index + 1]
        guard url == LibraryThumbnailCache.displayThumbnailURL(assetID: assetID, endpoint: endpoint) else { throw CancellationError() }
        let version = LibraryThumbnailCache.displayThumbnailVersion(updatedAt: updatedAt)
        if journal.jobs.contains(where: { $0.kind == .thumbnail && $0.assetID == assetID
                && ($0.url != url || $0.thumbnailVersion != version)
        }) {
            discard(journal.remove(lane: "cache", assetID: assetID))
        }
        journal.requeueFailures()
        let job = try journal.job(url: url, kind: .thumbnail, owner: owner,
                                  sourceRevision: updatedAt.ISO8601Format(), thumbnailVersion: version)
        try persist()
        return try await waitForResponse(job)
    }

    private func pump() {
        guard let authorization else { return }
        journal.requeueFailures()
        let previous = journal
        var created: [(LibraryTransferJournal.Job, URLSessionDownloadTask)] = []
        // Delegate delivery may temporarily leave completed tasks in this map;
        // It never exceeds the bounded native-transfer capacity.
        let capacity = nativeCapacity
        for var job in journal.jobs where job.state == .queued && nativeTasks.count + created.count < capacity {
            guard !journal.disabledLanes.contains(job.kind.lane), journal.owner == job.owner else { continue }
            if Self.isCacheWork(job.kind), !cacheResourcesAllowed {
                continue
            }
            if job.kind == .place {
                guard let endpoint = journal.placeEndpoint, !PlaceCacheKey.isPublicService(endpoint),
                      Self.sameOrigin(job.url, endpoint), job.url.path == endpoint.appending(path: "reverse").path else { continue }
            }
            let request = Self.request(for: job, authorization: authorization)
            let jobTransport: LibraryTransferTransport = job.kind == .export ? .background : transport
            let nativeSession = jobTransport == .foreground ? foregroundSession : session
            let task: URLSessionDownloadTask = if job.kind == .export, let data = job.resumeData {
                nativeSession.downloadTask(withResumeData: data)
            } else {
                nativeSession.downloadTask(with: request)
            }
            job.attemptID = UUID()
            job.transport = jobTransport
            task.taskDescription = LibraryTransferAttempt(jobID: job.id, attemptID: job.attemptID).description
            job.nativeTaskID = task.taskIdentifier
            job.submittedAt = Date()
            job.attempts += 1
            job.state = .running
            journal.update(job)
            created.append((job, task))
        }
        // Persist the batch before any task starts, without rewriting the whole
        // journal once per task. Roll back if durable submission fails.
        do { try persist() } catch {
            journal = previous
            for (_, task) in created {
                task.cancel()
            }
            return
        }
        for (job, task) in created {
            nativeTasks[job.id] = task
            #if DEBUG
                submittedTotal += 1
            #endif
            task.resume()
            if job.kind == .export {
                Self.logger.info("Export transfer submitted job=\(job.id.uuidString, privacy: .public) transport=background task=\(task.taskIdentifier)")
            }
        }
        scheduleExportRetry()
        #if DEBUG
            logStatus(force: false)
        #endif
    }

    func resourceConditionsChanged(allowed: Bool) {
        cacheResourcesAllowed = allowed
        if !allowed {
            for var job in journal.jobs where Self.isCacheWork(job.kind) && job.state == .running {
                nativeTasks.removeValue(forKey: job.id)?.cancel()
                job.state = .queued
                job.nativeTaskID = nil
                journal.update(job)
                resolve(job.id, result: .failure(CancellationError()))
            }
            try? persist()
        }
        pump()
    }

    #if DEBUG
        func logStatus(force: Bool = true) {
            let now = Date()
            guard force || now.timeIntervalSince(lastDiagnosticAt) >= 5 else { return }
            lastDiagnosticAt = now
            let timestamp = Date().ISO8601Format(.init(includingFractionalSeconds: true))
            let ready = journal.jobs.count { $0.state == .completed }
            let queued = journal.jobs.count { $0.state == .queued }
            let failed = journal.jobs.count { $0.state == .failed }
            let nativeCount = nativeTasks.count
            let running = nativeTasks.values.count { $0.state == .running }
            let suspended = nativeTasks.values.count { $0.state == .suspended }
            let completed = nativeTasks.values.count { $0.state == .completed }
            let waiting = waiters.values.reduce(0) { $0 + $1.count }
            let readyThumbnails = journal.jobs.count { $0.state == .completed && $0.kind == .thumbnail }
            let readyMetadata = journal.jobs.count { $0.state == .completed && $0.kind == .metadata }
            let waitingThumbnails = journal.jobs.count { waiters[$0.id]?.isEmpty == false && $0.kind == .thumbnail }
            let waitingMetadata = journal.jobs.count { waiters[$0.id]?.isEmpty == false && $0.kind == .metadata }
            let journalCount = journal.jobs.count
            let submitted = submittedTotal
            let received = receivedTotal
            let currentTransport = transport.rawValue
            Self.logger.info("Library transfer queue timestamp=\(timestamp, privacy: .public) transport=\(currentTransport, privacy: .public) native=\(nativeCount) running=\(running) suspended=\(suspended) completed=\(completed) queued=\(queued) ready=\(ready) failed=\(failed) waiters=\(waiting) readyThumbnails=\(readyThumbnails) readyMetadata=\(readyMetadata) waitingThumbnails=\(waitingThumbnails) waitingMetadata=\(waitingMetadata) journal=\(journalCount) submittedTotal=\(submitted) receivedTotal=\(received)")
        }
    #endif

    func received(id: UUID, nativeTaskID: Int, attemptID: UUID?, transport: LibraryTransferTransport,
                  response: HTTPURLResponse?, fileURL: URL?, errorCode: Int?, callbackAt: Date? = nil, resumeData: Data? = nil) async
    {
        #if DEBUG
            let context = await Self.diagnosticContext()
            let processingStarted = Date()
            let deliveryLagMs = max(0, Int(processingStarted.timeIntervalSince(callbackAt ?? processingStarted) * 1000))
        #endif
        guard var job = journal.jobs.first(where: { $0.id == id }), job.owner == journal.owner,
              journal.passes[job.kind.lane] == job.pass,
              job.accepts(nativeTaskID: nativeTaskID, attemptID: attemptID, transport: transport)
        else {
            if let fileURL {
                try? FileManager.default.removeItem(at: fileURL)
            }
            return
        }
        do {
            guard let response, let fileURL, errorCode == nil,
                  job.kind == .place || Self.sameOrigin(response.url, job.owner.endpoint),
                  let size = try (FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value,
                  size <= job.maximumBytes else { throw URLError(.badServerResponse) }
            job.statusCode = response.statusCode
            if (job.kind == .export && !(200 ..< 300).contains(response.statusCode))
                || (job.kind != .export && job.kind != .place && (response.statusCode >= 500 || response.statusCode == 408 || response.statusCode == 429))
            {
                throw URLError(.badServerResponse)
            }
            job.contentType = response.value(forHTTPHeaderField: "Content-Type")
            if job.kind == .place {
                job.responseRetryAfter = response.value(forHTTPHeaderField: "Retry-After")
            }
            if job.kind == .export {
                job.contentDisposition = response.value(forHTTPHeaderField: "Content-Disposition")
            }
            job.responseURL = response.url
            job.receivedBytes = size
            job.state = .completed
            job.resumeData = nil
            job.completedAt = Date()
            journal.update(job)
            try persist()
            #if DEBUG
                receivedTotal += 1
            #endif
            if job.kind == .export {
                let result = try fileResponse(for: job)
                fileWaiters.removeValue(forKey: job.id)?.resume(returning: result)
                fileWaiterIDs[job.id] = nil
                progressHandlers[job.id] = nil
                reportExport(job)
            } else {
                let result = try self.response(for: job)
                resolve(job.id, result: .success(result))
            }
            deliveryRevision &+= 1
            notifyDeliveryWaiters()
            if let responseHandler {
                Task { await responseHandler() }
            }
            #if DEBUG
                let processingMs = max(0, Int(Date().timeIntervalSince(processingStarted) * 1000))
                let submittedAt = job.submittedAt?.ISO8601Format(.init(includingFractionalSeconds: true)) ?? "unknown"
                Self.logger.info("Library transfer received \(context, privacy: .public) transport=\(transport.rawValue, privacy: .public) task=\(nativeTaskID) attempt=\(attemptID?.uuidString ?? "legacy", privacy: .public) submittedAt=\(submittedAt, privacy: .public) kind=\(job.kind.rawValue, privacy: .public) bytes=\(size) deliveryLagMs=\(deliveryLagMs) processingMs=\(processingMs)")
            #endif
        } catch {
            if let fileURL {
                try? FileManager.default.removeItem(at: fileURL)
            }
            job.state = .failed
            if job.kind == .place {
                job.completedAt = Date()
            }
            job.errorCode = errorCode ?? (error as? URLError)?.errorCode ?? URLError.badServerResponse.rawValue
            // URLSession usually restarts an unusable resume token itself. If
            // its temporary file/token is rejected, try one fresh GET instead.
            let restartWithoutResume = job.kind == .export && job.resumeData != nil
                && [NSURLErrorUnknown, NSURLErrorBadURL, NSURLErrorCannotOpenFile, NSURLErrorFileDoesNotExist].contains(job.errorCode!)
            if job.kind == .export {
                job.resumeData = restartWithoutResume ? nil : resumeData
                if let bytes = exportBytes[job.id] {
                    job.receivedBytes = bytes.received
                    job.expectedBytes = bytes.expected
                }
            }
            if restartWithoutResume {
                job.state = .queued
                job.errorCode = nil
                Self.logger.info("Export recovery restarting without unusable resume data job=\(job.id.uuidString, privacy: .public)")
            }
            job.retryAfter = Date().addingTimeInterval(job.retryDelay)
            journal.update(job)
            if (try? persist()) != nil {
                deliveryRevision &+= 1
                notifyDeliveryWaiters()
                if let responseHandler {
                    Task { await responseHandler() }
                }
            }
            if !restartWithoutResume, job.kind != .export || !LibraryTransferJournal.Job.isRecoverable(job.errorCode) {
                resolve(job.id, result: .failure(URLError(URLError.Code(rawValue: job.errorCode!))))
            }
            reportExport(job)
            scheduleExportRetry()
        }
    }

    func completed(id: UUID, nativeTaskID: Int, attemptID: UUID?, transport: LibraryTransferTransport, errorCode: Int?, resumeData: Data? = nil) async {
        guard journal.jobs.first(where: { $0.id == id })?.accepts(nativeTaskID: nativeTaskID, attemptID: attemptID, transport: transport) == true else { return }
        nativeTasks[id] = nil
        if let job = journal.jobs.first(where: { $0.id == id }), job.state == .running {
            await received(id: id, nativeTaskID: nativeTaskID, attemptID: attemptID, transport: transport,
                           response: nil, fileURL: nil, errorCode: errorCode, resumeData: resumeData)
        }
        pump()
    }

    private func scheduleExportRetry() {
        exportRetry?.cancel()
        exportRetry = nil
        guard authorization != nil, let next = journal.jobs.filter({
            $0.kind == .export && $0.state == .failed && LibraryTransferJournal.Job.isRecoverable($0.errorCode)
        }).compactMap(\.retryAfter).min() else { return }
        let delay = max(0.1, next.timeIntervalSinceNow)
        exportRetry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.pump()
        }
    }

    func handleBackgroundEvents(completion: @escaping @Sendable () async -> Void) async {
        eventsCompletion = completion
        await start()
    }

    fileprivate func finishedEvents() async {
        guard let completion = eventsCompletion else { return }
        eventsCompletion = nil
        await completion()
    }

    private func response(for job: LibraryTransferJournal.Job) throws -> Response {
        let file = try fileResponse(for: job)
        return try Response(data: Data(contentsOf: file.fileURL), response: file.response)
    }

    private func fileResponse(for job: LibraryTransferJournal.Job) throws -> FileResponse {
        guard job.owner == journal.owner, let status = job.statusCode,
              let response = HTTPURLResponse(url: job.responseURL ?? job.url, statusCode: status, httpVersion: nil,
                                             headerFields: ["Content-Type": job.contentType ?? "application/octet-stream",
                                                            "Retry-After": job.responseRetryAfter ?? "",
                                                            "Content-Disposition": job.contentDisposition ?? ""])
        else { throw URLError(.badServerResponse) }
        let url = rootURL.appending(path: job.responseFilename)
        guard FileManager.default.fileExists(atPath: url.path) else { throw URLError(.fileDoesNotExist) }
        return FileResponse(fileURL: url, response: response)
    }

    private func detach(waiter: UUID, jobID: UUID) {
        waiters[jobID]?.removeValue(forKey: waiter)?.resume(throwing: CancellationError())
        if waiters[jobID]?.isEmpty == true {
            waiters[jobID] = nil
        }
    }

    private func resolve(_ id: UUID, result: Result<Response, Error>) {
        if case let .failure(error) = result {
            fileWaiters.removeValue(forKey: id)?.resume(throwing: error)
            fileWaiterIDs[id] = nil
            progressHandlers[id] = nil
        }
        let continuations = waiters.removeValue(forKey: id) ?? [:]
        for continuation in continuations.values {
            continuation.resume(with: result)
        }
    }

    private func discard(_ jobs: [LibraryTransferJournal.Job], committed: Bool = false) {
        notifyDeliveryWaiters()
        if committed {
            importRevision &+= UInt64(jobs.count { $0.state == .completed })
        }
        for job in jobs {
            nativeTasks.removeValue(forKey: job.id)?.cancel()
            exportBytes[job.id] = nil
            resolve(job.id, result: .failure(CancellationError()))
            try? FileManager.default.removeItem(at: rootURL.appending(path: job.responseFilename))
        }
    }

    private func persist() throws {
        try journal.save(to: journalURL)
    }

    private static func sameOrigin(_ url: URL?, _ endpoint: URL) -> Bool {
        guard let url else { return false }
        return url.scheme?.lowercased() == endpoint.scheme?.lowercased()
            && url.host()?.lowercased() == endpoint.host()?.lowercased() && url.port == endpoint.port
    }

    private static func isCacheWork(_ kind: LibraryTransferKind) -> Bool {
        kind.lane == "cache" || kind == .place
    }

    nonisolated static func request(for job: LibraryTransferJournal.Job, authorization: String) -> URLRequest {
        var request = URLRequest(url: job.url)
        if job.kind == .place {
            request.setValue("Remmich (+https://github.com/Ender-Wang/Remmich)", forHTTPHeaderField: "User-Agent")
        } else {
            request.setValue("Bearer \(authorization)", forHTTPHeaderField: "Authorization")
        }
        request.setValue(job.kind == .export ? "*/*" : job.kind == .thumbnail ? "image/*" : "application/json", forHTTPHeaderField: "Accept")
        return request
    }
}

/// URLSession's temporary file must be moved before returning from its delegate.
/// The serial delivery chain also drains journal writes before finishing OS events.
private final nonisolated class LibraryTransferDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private static let logger = Logger(subsystem: "io.github.ender-wang.Remmich", category: "LibraryTransfers")
    let rootURL: URL
    let queue: LibraryTransferQueue
    private var delivery: Task<Void, Never>?
    private var progressReportedAt: [UUID: TimeInterval] = [:]

    init(rootURL: URL, queue: LibraryTransferQueue) {
        self.rootURL = rootURL
        self.queue = queue
    }

    func urlSession(_: URLSession, downloadTask: URLSessionDownloadTask, didWriteData _: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64)
    {
        guard let attempt = LibraryTransferAttempt(description: downloadTask.taskDescription) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - (progressReportedAt[attempt.jobID] ?? 0) >= 0.2
            || (totalBytesExpectedToWrite > 0 && totalBytesWritten >= totalBytesExpectedToWrite) else { return }
        progressReportedAt[attempt.jobID] = now
        let nativeTaskID = downloadTask.taskIdentifier
        Task { [queue] in
            await queue.exportProgress(id: attempt.jobID, nativeTaskID: nativeTaskID, attemptID: attempt.attemptID,
                                       received: totalBytesWritten, expected: totalBytesExpectedToWrite)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        #if DEBUG
            let callbackAt: Date? = Date()
        #else
            let callbackAt: Date? = nil
        #endif
        guard let attempt = LibraryTransferAttempt(description: downloadTask.taskDescription) else { return }
        let nativeTaskID = downloadTask.taskIdentifier
        let transport: LibraryTransferTransport = session.configuration.identifier == nil ? .foreground : .background
        let destination = rootURL.appending(path: attempt.responseFilename(nativeTaskID: nativeTaskID))
        var failure: Int?
        do {
            try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.moveItem(at: location, to: destination)
            #if os(iOS)
                try FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: destination.path)
            #endif
        } catch { failure = URLError.cannotWriteToFile.rawValue }
        let response = downloadTask.response as? HTTPURLResponse
        let previous = delivery
        delivery = Task { [queue, failure] in
            await previous?.value
            await queue.received(id: attempt.jobID, nativeTaskID: nativeTaskID, attemptID: attempt.attemptID, transport: transport,
                                 response: response, fileURL: failure == nil ? destination : nil, errorCode: failure, callbackAt: callbackAt)
        }
    }

    #if DEBUG
        func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
            let now = Date()
            let timestamp = now.ISO8601Format(.init(includingFractionalSeconds: true))
            let nativeTaskID = task.taskIdentifier
            let transport = session.configuration.identifier == nil ? "foreground" : "background"
            let attempt = LibraryTransferAttempt(description: task.taskDescription)?.attemptID?.uuidString ?? "legacy"
            let transaction = metrics.transactionMetrics.last
            func milliseconds(_ start: Date?, _ end: Date?) -> Int {
                guard let start, let end else { return -1 }
                return max(0, Int(end.timeIntervalSince(start) * 1000))
            }
            let totalMs = Int(metrics.taskInterval.duration * 1000)
            let preRequestMs = milliseconds(metrics.taskInterval.start, metrics.transactionMetrics.first?.requestStartDate)
            let networkMs = milliseconds(transaction?.requestStartDate, transaction?.responseEndDate)
            let firstByteMs = milliseconds(transaction?.requestStartDate, transaction?.responseStartDate)
            let dnsMs = milliseconds(transaction?.domainLookupStartDate, transaction?.domainLookupEndDate)
            let connectMs = milliseconds(transaction?.connectStartDate, transaction?.connectEndDate)
            let tlsMs = milliseconds(transaction?.secureConnectionStartDate, transaction?.secureConnectionEndDate)
            let fetchDelayMs = milliseconds(metrics.taskInterval.start, metrics.transactionMetrics.first?.fetchStartDate)
            let reusedConnection = transaction.map { $0.isReusedConnection ? 1 : 0 } ?? -1
            let callbackLagMs = milliseconds(metrics.taskInterval.end, now)
            let networkProtocol = transaction?.networkProtocolName ?? "unknown"
            Self.logger.info("Library transfer metrics timestamp=\(timestamp, privacy: .public) transport=\(transport, privacy: .public) task=\(nativeTaskID) attempt=\(attempt, privacy: .public) totalMs=\(totalMs) preRequestMs=\(preRequestMs) fetchDelayMs=\(fetchDelayMs) networkMs=\(networkMs) firstByteMs=\(firstByteMs) dnsMs=\(dnsMs) connectMs=\(connectMs) tlsMs=\(tlsMs) reusedConnection=\(reusedConnection) callbackLagMs=\(callbackLagMs) protocol=\(networkProtocol, privacy: .public)")
        }
    #endif

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let attempt = LibraryTransferAttempt(description: task.taskDescription) else { return }
        progressReportedAt[attempt.jobID] = nil
        let transport: LibraryTransferTransport = session.configuration.identifier == nil ? .foreground : .background
        let previous = delivery
        let code = (error as? URLError)?.errorCode
        let resumeData = (error as NSError?)?.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
        let nativeTaskID = task.taskIdentifier
        delivery = Task { [queue] in
            await previous?.value
            await queue.completed(id: attempt.jobID, nativeTaskID: nativeTaskID, attemptID: attempt.attemptID, transport: transport, errorCode: code, resumeData: resumeData)
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession _: URLSession) {
        let previous = delivery
        delivery = Task { [queue] in
            await previous?.value
            await queue.finishedEvents()
        }
    }
}
