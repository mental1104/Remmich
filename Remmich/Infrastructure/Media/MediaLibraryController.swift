import AVKit
import Foundation
import Nuke
import Observation
import OSLog
import Photos

/// 已实际选用的展示资源来源；Immich资源可能来自现有缓存，不将来源标签当作网络字节统计。
nonisolated enum MediaReadOrigin: String, Sendable {
    case devicePhotos = "On this device"
    case immichResource = "Immich or cache"
}

/// 来源记录绑定远端当前版本，不能让同资产旧图的来源标签冒充新版本。
private nonisolated struct MediaReadOriginKey: Hashable {
    let assetID: String
    let revision: Date
}

/// A viewer observes only its own asset/version, rather than every completed grid request.
@MainActor @Observable private final class MediaReadOriginBox {
    var value: MediaReadOrigin?
    var retired = false
    @ObservationIgnored var lastUse: UInt64

    init(lastUse: UInt64) {
        self.lastUse = lastUse
    }

    func retire() {
        // Even an observed nil must notify on eviction so its reader can subscribe to a new box.
        retired = true
        value = nil
    }
}

@MainActor
@Observable
final class MediaLibraryController {
    struct ViewerPreviewCacheEntry {
        let image: UIImage
        let isFinal: Bool
    }

    private nonisolated static let logger = Logger(
        subsystem: "io.github.ender-wang.Remmich",
        category: "MediaPerformance"
    )

    private(set) var scope: MediaAccountScope?
    private(set) var activeAPIURL: URL?
    /// 登录会话代际不随同账号的地址重检变化；账号、凭证或登出会退休旧查看器。
    private(set) var playbackSessionGeneration = UUID()
    private(set) var pipeline: ImagePipeline?
    private(set) var downloadService: MediaDownloadService?
    private let imageDataLoader: (any DataLoading)?
    @ObservationIgnored weak var storagePresenceOwner: MediaLibraryController?
    let localSearch = LocalSearchController()
    let savedPhotosLibrary: SavedPhotosLibrary?
    let localMediaMatches: LocalMediaMatchController
    @ObservationIgnored private let localPhotoReader: any LocalPhotoMediaReading
    @ObservationIgnored private let localLivePhotoReader: any LocalLivePhotoMediaReading
    @ObservationIgnored private let localLivePhotoRemote: (any LocalMediaMatchingReading)?
    @ObservationIgnored private var mediaReadOrigins: [MediaReadOriginKey: MediaReadOriginBox] = [:]
    @ObservationIgnored private var mediaReadOriginClock: UInt64 = 0
    @ObservationIgnored private var hlsCapability: (owner: UUID, endpoint: URL, enabled: Bool, expires: Date)?
    private struct HLSFallbackKey: Hashable {
        let assetID: String
        let revision: Date
        let owner: UUID
        let endpoint: URL
    }

    @ObservationIgnored private var hlsFallbackUntil: [HLSFallbackKey: Date] = [:]
    #if DEBUG
        @ObservationIgnored private var thumbnailRouteCounts: [String: Int] = [:]
        @ObservationIgnored private var mediaRequestFactoryCounts: [String: Int] = [:]
        @ObservationIgnored private var actualPhotosReaderCalls: [String: Int] = ["thumbnail": 0, "preview": 0, "fullSize": 0, "original": 0]
        @ObservationIgnored private var thumbnailRouteSave: Task<Void, Never>?
        private let thumbnailRouteSession = UUID().uuidString
    #endif

    /// Debug验收只累计缩略图路由；与请求工厂计数分开，不含照片身份或媒体内容。
    private func recordThumbnailRoute(_ event: String, descriptor: MediaRequestDescriptor) {
        #if DEBUG
            guard descriptor.derivative == .thumbnail else { return }
            thumbnailRouteCounts[event, default: 0] += 1
            scheduleThumbnailRouteSave()
        #endif
    }

    /// 仅统计外层ImageRequest工厂调用（含缓存查询、预取和nil结果），不代表执行读取或网络请求。
    private func recordMediaRequestFactoryCall(for descriptor: MediaRequestDescriptor) {
        #if DEBUG
            mediaRequestFactoryCounts[descriptor.derivative.rawValue, default: 0] += 1
            scheduleThumbnailRouteSave()
        #endif
    }

    #if DEBUG
        /// 由真实PhotoKit requestImage调用点回报；缓存命中、身份检查失败及只创建请求不计入。
        private func recordActualPhotosReaderCall(for descriptor: MediaRequestDescriptor, isOriginal: Bool) {
            let key = isOriginal ? "original" : descriptor.derivative == .original ? "currentForOriginalDescriptor" : descriptor.derivative.rawValue
            actualPhotosReaderCalls[key, default: 0] += 1
            scheduleThumbnailRouteSave()
        }

        private func scheduleThumbnailRouteSave() {
            guard thumbnailRouteSave == nil else { return }
            thumbnailRouteSave = Task { [weak self] in
                guard let self else { return }
                while true {
                    try? await Task.sleep(for: .milliseconds(300))
                    let snapshot = currentThumbnailRouteSnapshot
                    let data = try? JSONEncoder().encode(snapshot)
                    if let data {
                        await Task.detached(priority: .utility) {
                            guard let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
                            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                            try? data.write(to: directory.appendingPathComponent("thumbnail-routing-debug.json"), options: .atomic)
                        }.value
                    }
                    if snapshot == currentThumbnailRouteSnapshot {
                        thumbnailRouteSave = nil; return
                    }
                }
            }
        }

        private var currentThumbnailRouteSnapshot: ThumbnailRouteSnapshot {
            let authorization = switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
            case .notDetermined: "notDetermined"
            case .restricted: "restricted"
            case .denied: "denied"
            case .authorized: "authorized"
            case .limited: "limited"
            @unknown default: "unknown"
            }
            return ThumbnailRouteSnapshot(session: thumbnailRouteSession, counts: thumbnailRouteCounts,
                                          identityLookups: localMediaMatches.displayLookupDiagnostics,
                                          requestCounts: mediaRequestFactoryCounts,
                                          actualPhotosReaderCalls: actualPhotosReaderCalls,
                                          localMatchingEnabled: localMediaMatches.enabled,
                                          photosAuthorization: authorization,
                                          associationCount: localMediaMatches.metadataMatches + localMediaMatches.checksumMatches,
                                          preloading: thumbnailPreloader.statistics)
        }

        private nonisolated struct ThumbnailRouteSnapshot: Encodable, Equatable, Sendable {
            let session: String
            let counts: [String: Int]
            let identityLookups: [String: Int]
            let requestCounts: [String: Int]
            let requestCountsMeaning = "Outer ImageRequest factory invocations, including cache queries, prefetch and nil results; not executed loads or network requests. Unobserved derivatives are omitted."
            let requestCountsCoverage = ["imageRequest(useLocalPhotos: true)", "viewerOriginalRequest returning a preferred Photos request"]
            let actualPhotosReaderCalls: [String: Int]
            let actualPhotosReaderCallsMeaning = "PHImageManager.requestImage calls actually started by the matched-Photos image reader. The original count uses the actual PhotoKit version option; current calls use the caller's media derivative. Not network transfers."
            let actualPhotosReaderCallsCoverage = "MediaLibraryController matched-Photos thumbnail/preview/fullSize/original image loads only. Excludes standalone Saved Photos mode, video/Live Photo playback, exports and checksum resource reads."
            let localMatchingEnabled: Bool
            let photosAuthorization: String
            let associationCount: Int
            let preloading: IncrementalThumbnailPreloader<MediaRequestDescriptor>.Statistics
        }
    #endif

    /// UI完成回调覆盖直接缓存/远端请求，避免只记录本机优先通路造成成功偏差。
    func recordThumbnailUICompletion(_ result: Result<ImageResponse, Error>, descriptor: MediaRequestDescriptor, deliveredDuringScroll: Bool = false) {
        guard descriptor.derivative == .thumbnail else { return }
        switch result {
        case let .success(response):
            recordThumbnailRoute(response.cacheType == .memory ? "ui.success.memory" : response.cacheType == .disk ? "ui.success.disk" : "ui.success.loaded", descriptor: descriptor)
            if deliveredDuringScroll {
                recordThumbnailRoute("ui.success.duringScroll", descriptor: descriptor)
            }
            #if DEBUG
                LiveDeviceAcceptanceProbe.current?.serverThumbnailDelivered(descriptor, media: self)
            #endif
        case let .failure(error):
            let category: String = if let failure = error as? ImagePipeline.Error {
                switch failure {
                case .cancelled: "cancelled"
                case .dataMissingInCache: "cacheMiss"
                case .imageRequestMissing: "missingRequest"
                case .pipelineInvalidated: "invalidated"
                case .decodingFailed, .decoderNotRegistered: "decode"
                case let .dataLoadingFailed(underlying):
                    if let loader = underlying as? DataLoader.Error, case let .statusCodeUnacceptable(code) = loader {
                        (500 ... 599).contains(code) ? "http5xx" : (400 ... 499).contains(code) ? "http4xx" : "httpOther"
                    } else {
                        (underlying as NSError).code == NSURLErrorCancelled ? "cancelled" : "transportOrLocalUnavailable"
                    }
                default: "other"
                }
            } else {
                error is CancellationError || (error as NSError).code == NSURLErrorCancelled ? "cancelled" : "other"
            }
            recordThumbnailRoute("ui.failure." + category, descriptor: descriptor)
            if category != "cancelled" {
                let linked = localMediaMatches.association(assetID: descriptor.assetID, revision: descriptor.updatedAt) != nil
                recordThumbnailRoute(linked ? "ui.failure.withAssociation" : activeAPIURL == nil ? "ui.failure.noAssociationOffline" : "ui.failure.noAssociationOnline", descriptor: descriptor)
            }
        }
    }

    private var localPhotoFallbackPipeline: ImagePipeline?
    private weak var localPhotoFallbackOwner: ImagePipeline?
    private static let savedPhotosFiles = MediaExportFiles(
        root: FileManager.default.temporaryDirectory.appending(path: "RemmichSavedPhotos", directoryHint: .isDirectory)
    )
    @ObservationIgnored private var savedLivePhotoFiles: [String: MediaShareFile] = [:]

    var canDownloadAssets: Bool {
        savedPhotosLibrary == nil
    }

    let timelineResidency = TimelineThumbnailResidency()

    private var session: AccountSession?
    let management: LibraryManagementController
    let photoBackups = PhotoBackupController.production()
    /// 页面和自动驱动持有同一组织Controller，避免关闭页面后丢失前台自动化或另造成员队列。
    @ObservationIgnored lazy var photoBackupAlbumSync = PhotoBackupAlbumSyncController(matching: localMediaMatches)
    @ObservationIgnored lazy var photoBackupAlbumAutomation = PhotoBackupAlbumAutomation(sync: photoBackupAlbumSync, backup: photoBackups, matching: localMediaMatches)
    let exports: MediaExportController
    @ObservationIgnored private var exportRequestIDs: [String: [String]] = [:]
    @ObservationIgnored private var exportManifestLoad: Task<[String: [String]], Never>?
    @ObservationIgnored private var exportManifestSave: Task<Void, Never>?
    private var prefetcher: ImagePrefetcher?
    private var viewerPrefetcher: ImagePrefetcher?
    private var viewerPrefetchRequests: [MediaRequestDescriptor: ImageRequest] = [:]
    @ObservationIgnored private var viewerSessionIDs: Set<UUID> = []
    @ObservationIgnored private var pendingViewerOriginals: [String: TimelineAssetSummary] = [:]
    @ObservationIgnored private var viewerMotionCleanup: Task<Void, Never>?
    private var residencyLoadTask: Task<Void, Never>?
    @ObservationIgnored private let thumbnailPreloader = IncrementalThumbnailPreloader<MediaRequestDescriptor>()
    @ObservationIgnored private var thumbnailPreheatDesired = Set<MediaRequestDescriptor>()
    @ObservationIgnored private var thumbnailPreheatPending = Set<MediaRequestDescriptor>()
    @ObservationIgnored private var thumbnailPreheatRetryCounts: [MediaRequestDescriptor: Int] = [:]
    @ObservationIgnored private var thumbnailPreheatRetryTask: Task<Void, Never>?
    private var lastTimelinePlan = TimelineResidencyPlan.empty
    private var lastTimelineTargetPixels: MediaPixelSize?
    private var residencyScopeGeneration = 0
    private var residencyPreloadGeneration = 0
    private var startupTraceStartedAt: Date?
    @ObservationIgnored private var openingPhotosSignal: AsyncStream<Void>.Continuation?
    private(set) var awaitsFirstVisibleStartupPhoto = false
    var hasShownStartupPhoto: Bool {
        startupTraceStartedAt != nil && !awaitsFirstVisibleStartupPhoto
    }

    private var didLogShellPresentation = false
    private var timelinePresentationStartedAt: Date?
    private var didLogFirstTimelineThumbnail = false
    private var pendingTimelineContentTrace: TimelineContentTrace?
    private var warmedThumbnailURLs: [String: URL] = [:]
    private(set) var thumbnailInventoryRevision = 0
    private let profileImageCache = ProfileImageCache()
    private let profileImageSession: URLSession
    private var profileImageCacheTask: Task<Void, Never>?
    private var cachedProfileImageURL: URL?
    private var profileImageCacheRevision = 0

    /// 默认沿用现有网络/导出依赖；profileImageSession隔离头像，localLivePhotoReader/remote仅替换本机读取与fresh详情来源。
    /// imageDataLoader/exports提供原图片与导出服务，localMediaMatches/localPhotoReader保留普通本机路由；remote为nil时使用当前鉴权client。
    init(imageDataLoader: (any DataLoading)? = nil, exports: MediaExportController? = nil,
         localMediaMatches: LocalMediaMatchController? = nil,
         localPhotoReader: any LocalPhotoMediaReading = PhotoKitLocalPhotoMediaReader(), profileImageSession: URLSession = .shared,
         localLivePhotoReader: any LocalLivePhotoMediaReading = PhotoKitLocalLivePhotoMediaReader(), remote: (any LocalMediaMatchingReading)? = nil,
         management: LibraryManagementController = LibraryManagementController())
    {
        self.imageDataLoader = imageDataLoader
        self.management = management
        self.exports = exports ?? MediaExportController()
        self.localMediaMatches = localMediaMatches ?? LocalMediaMatchController.production()
        self.localPhotoReader = localPhotoReader
        self.localLivePhotoReader = localLivePhotoReader
        localLivePhotoRemote = remote
        self.profileImageSession = profileImageSession
        savedPhotosLibrary = nil
    }

    #if DEBUG
        /// searchUITestPipeline是宿主独立内存/拒绝网络的管线；exports仍为隔离临时依赖，不配置真实账号或队列。
        convenience init(searchUITestPipeline: ImagePipeline, exports: MediaExportController) {
            self.init(exports: exports)
            pipeline = searchUITestPipeline
        }
    #endif

    /// Saved Photos仍由独立库和scope提供媒体；专用远端配对helper在此模式直接miss，不复用原片导出。
    init(savedPhotosLibrary: SavedPhotosLibrary, scope: MediaAccountScope) {
        management = LibraryManagementController()
        self.savedPhotosLibrary = savedPhotosLibrary
        self.scope = scope
        localMediaMatches = LocalMediaMatchController.production()
        localPhotoReader = PhotoKitLocalPhotoMediaReader()
        localLivePhotoReader = PhotoKitLocalLivePhotoMediaReader()
        localLivePhotoRemote = nil
        profileImageSession = .shared
        imageDataLoader = nil
        exports = MediaExportController()
        var configuration = ImagePipeline.Configuration()
        configuration.imageCache = ImageCache(costLimit: 24 * 1024 * 1024, countLimit: 240)
        configuration.dataCache = nil
        let pipeline = ImagePipeline(configuration: configuration)
        self.pipeline = pipeline
        prefetcher = ImagePrefetcher(pipeline: pipeline, destination: .memoryCache, maxConcurrentRequestCount: 3)
        viewerPrefetcher = ImagePrefetcher(pipeline: pipeline, destination: .memoryCache, maxConcurrentRequestCount: 2)
    }

    func configure(session: AccountSession, activeEndpoint: URL?) {
        if self.session != session {
            playbackSessionGeneration = UUID()
        }
        photoBackups.localMatches = localMediaMatches
        localMediaMatches.backupAssociationLoader = { [weak backups = photoBackups] scope in
            try await backups?.matchingAssociations(scope: scope) ?? []
        }
        localMediaMatches.backupAssociationSaver = { [weak backups = photoBackups] values, scope in
            guard let backups else { throw CancellationError() }
            try await backups.cacheMatchingAssociations(values, scope: scope)
        }
        localMediaMatches.completedBackupLoader = { [weak backups = photoBackups] scope in
            try await backups?.completedDisplayJobs(scope: scope) ?? []
        }
        let startedAt = Date()
        let nextScope = MediaAccountScope(session: session)
        if scope != nextScope {
            clearAll()
            let clearedAt = Date()
            scope = nextScope
            videoNetworkSample = nil
            let pipeline = Self.makePipeline(scope: nextScope, imageDataLoader: imageDataLoader, metric: { [weak self] sample in
                Task { @MainActor [weak self] in self?.acceptVideoNetworkSample(sample, scope: nextScope) }
            })
            self.pipeline = pipeline
            let dataCache = pipeline.configuration.dataCache
            exportManifestLoad = Task.detached(priority: .utility) {
                guard let data = dataCache?.cachedData(for: "remmich-export-sources-v1") else { return [:] }
                return (try? JSONDecoder().decode([String: [String]].self, from: data)) ?? [:]
            }
            let pipelineAt = Date()
            prefetcher = ImagePrefetcher(
                pipeline: pipeline,
                destination: .memoryCache,
                maxConcurrentRequestCount: 3
            )
            viewerPrefetcher = ImagePrefetcher(
                pipeline: pipeline,
                destination: .memoryCache,
                maxConcurrentRequestCount: 2
            )
            let prefetchersAt = Date()
            downloadService = MediaDownloadService(
                token: session.accessToken,
                namespace: nextScope.cacheNamespace
            )
            Self.logger.info(
                "Media scope configured clearMs=\(Self.elapsedMilliseconds(from: startedAt, to: clearedAt)) pipelineMs=\(Self.elapsedMilliseconds(from: clearedAt, to: pipelineAt)) prefetcherMs=\(Self.elapsedMilliseconds(from: pipelineAt, to: prefetchersAt)) downloadMs=\(Self.elapsedMilliseconds(from: prefetchersAt, to: Date()))"
            )
        }
        self.session = session
        activeAPIURL = activeEndpoint
        management.configure(session: session, endpoint: activeEndpoint)
        localSearch.configure(scope: nextScope, client: management.client, owner: management.generation)
        photoBackups.automaticConditionsChanged(using: management, scope: nextScope)
        photoBackupAlbumAutomation.conditionsChanged(using: management, scope: nextScope)
        localMediaMatches.restoreAndRefresh(using: management, scope: nextScope)
        photoBackups.didConfirmDownloadedCopy = { [weak exports] binding in exports?.acceptDownloadedBinding(binding) }
        localMediaMatches.downloadedBinding = { [weak exports] id in exports?.binding(for: id) }
        exports.configure(media: self, scope: nextScope)
        let profileStartedAt = Date()
        prepareProfileImageCache(scope: nextScope, session: session, endpoint: activeEndpoint)
        Self.logger.info(
            "Media configuration finished profileCacheMs=\(Self.elapsedMilliseconds(since: profileStartedAt)) totalMs=\(Self.elapsedMilliseconds(since: startedAt))"
        )
    }

    func updateRoute(_ endpoint: URL?) {
        activeAPIURL = endpoint
        management.configure(session: session, endpoint: endpoint)
        localSearch.configure(scope: scope, client: management.client, owner: management.generation)
        photoBackups.automaticConditionsChanged(using: management, scope: scope)
        photoBackupAlbumAutomation.conditionsChanged(using: management, scope: scope)
        localMediaMatches.restoreAndRefresh(using: management, scope: scope)
        guard let scope, let session else { return }
        prepareProfileImageCache(scope: scope, session: session, endpoint: endpoint)
        if endpoint != nil {
            exports.recoverInterruptedDownloads()
        }
    }

    @ObservationIgnored private var videoNetworkSample: VideoNetworkSample?
    @ObservationIgnored private var videoUnmeteredWiFi = false
    private(set) var videoNetworkRevision = 0

    /// Called by the existing NWPath monitor, including before its initial route-evaluation fast exit.
    func videoNetworkPathChanged(unmeteredWiFi: Bool) {
        videoUnmeteredWiFi = unmeteredWiFi
        videoNetworkSample = nil
        videoNetworkRevision &+= 1
    }

    var shouldConserveVideoBandwidth: Bool {
        !videoUnmeteredWiFi
    }

    func shouldPreferOriginalVideo(originalBitrate: Double?) -> Bool {
        guard let activeAPIURL, let sample = videoNetworkSample else { return false }
        return sample.prefersOriginal(endpoint: activeAPIURL, unmeteredWiFi: videoUnmeteredWiFi,
                                      originalBitrate: originalBitrate, now: Date())
    }

    #if DEBUG
        func videoNetworkDiagnostics(originalBitrate: Double?) -> [String: Any] {
            ["originalBitrateMbps": (originalBitrate ?? 0) / 1_000_000,
             "unmeteredWiFi": videoUnmeteredWiFi,
             "hasMeasurement": videoNetworkSample != nil,
             "privatePeer": videoNetworkSample?.privatePeer ?? false,
             "measuredMbps": (videoNetworkSample?.bitsPerSecond ?? 0) / 1_000_000,
             "sampleAgeSeconds": videoNetworkSample.map { Date().timeIntervalSince($0.recordedAt) } ?? -1,
             "originalEligible": shouldPreferOriginalVideo(originalBitrate: originalBitrate)]
        }
    #endif

    private func acceptVideoNetworkSample(_ sample: VideoNetworkSample, scope: MediaAccountScope) {
        guard self.scope == scope, let activeAPIURL, VideoNetworkSample.sameOrigin(sample.endpoint, activeAPIURL) else { return }
        videoNetworkSample = sample
    }

    func exportTransferOwner(using transfers: LibraryTransferQueue) async throws -> LibraryTransferOwner {
        guard let session, let scope else { throw CancellationError() }
        let restored = await transfers.restoredExportOwner(session: session)
        guard let endpoint = activeAPIURL ?? restored?.endpoint else { throw MediaExportFailure.connectionRequired }
        try await transfers.configure(session: session, endpoint: endpoint)
        guard self.scope == scope, self.session == session else { throw CancellationError() }
        return LibraryTransferOwner(session: session, endpoint: endpoint)
    }

    func beginTimelinePresentation() {
        guard timelinePresentationStartedAt == nil else { return }
        timelinePresentationStartedAt = Date()
        #if DEBUG
            StartupReadinessTrace.record("timelinePresentation")
        #endif
        didLogFirstTimelineThumbnail = false
        let startupElapsed = startupTraceStartedAt.map { Self.elapsedMilliseconds(since: $0) } ?? -1
        Self.logger.info(
            "Timeline presentation started startupElapsedMs=\(startupElapsed)"
        )
    }

    func beginTimelineContentPresentation(_ name: String) {
        pendingTimelineContentTrace = TimelineContentTrace(name: name, startedAt: Date())
        Self.logger.info("Timeline content activated content=\(name, privacy: .public)")
    }

    func beginStartupTrace(at date: Date) {
        resumeOpeningPhotosHydration()
        awaitsFirstVisibleStartupPhoto = true
        startupTraceStartedAt = date
        #if DEBUG
            StartupReadinessTrace.begin(at: date)
        #endif
        didLogShellPresentation = false
        timelinePresentationStartedAt = nil
        didLogFirstTimelineThumbnail = false
    }

    func openingPhotosEvents() -> AsyncStream<Void> {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        openingPhotosSignal = continuation
        return stream
    }

    func resumeOpeningPhotosHydration() {
        openingPhotosSignal?.yield(())
        openingPhotosSignal?.finish()
        openingPhotosSignal = nil
    }

    func noteVisibleStartupPhoto() {
        guard awaitsFirstVisibleStartupPhoto else { return }
        #if DEBUG
            StartupReadinessTrace.record("firstVisiblePhoto")
        #endif
        awaitsFirstVisibleStartupPhoto = false
        resumeOpeningPhotosHydration()
    }

    func logShellPresented() {
        guard !didLogShellPresentation else { return }
        didLogShellPresentation = true
        #if DEBUG
            StartupReadinessTrace.record("shellPresented")
        #endif
        let startupElapsed = startupTraceStartedAt.map { Self.elapsedMilliseconds(since: $0) } ?? -1
        Self.logger.info("App shell appeared startupElapsedMs=\(startupElapsed)")
    }

    /// descriptor固定资源/规格，priority为当前界面优先级，useSavedPhotos允许复用同模式离线回执。
    /// 远程派生图明确选edited=true并隔离旧缓存；显式original及本地Saved Photos保持原有读取语义。
    func imageRequest(
        for descriptor: MediaRequestDescriptor,
        priority: ImageRequest.Priority = .normal,
        useSavedPhotos: Bool = true,
        useLocalPhotos: Bool = true,
        isSpeculative: Bool = false
    ) -> ImageRequest? {
        makeImageRequest(for: descriptor, priority: priority, useSavedPhotos: useSavedPhotos,
                         useLocalPhotos: useLocalPhotos, bypassConfirmedPhotoPolicy: false, isSpeculative: isSpeculative)
    }

    /// Only the guarded preferred-source reader may create an explicit Immich fallback.
    private func makeImageRequest(for descriptor: MediaRequestDescriptor, priority: ImageRequest.Priority,
                                  useSavedPhotos: Bool, useLocalPhotos: Bool,
                                  bypassConfirmedPhotoPolicy: Bool, isSpeculative: Bool = false) -> ImageRequest?
    {
        let preferPhotos = useLocalPhotos || (!bypassConfirmedPhotoPolicy
            && localMediaMatches.requiresConfirmedPhotoSource && descriptor.derivative != .original)
        if useLocalPhotos {
            recordMediaRequestFactoryCall(for: descriptor)
        }
        if let savedPhotosLibrary {
            guard let item = savedPhotosLibrary.item(timelineID: descriptor.assetID), let scope else { return nil }
            let id = descriptor.cacheKey(in: scope)
            if descriptor.derivative == .original {
                return ImageRequest(id: id, data: { try await SavedPhotosLibrary.originalImageData(item) },
                                    priority: priority, options: [.disableDiskCache])
            }
            let limit = descriptor.derivative == .fullSize ? 4096 : descriptor.derivative == .thumbnail ? 1024 : 2048
            let pixels = descriptor.targetPixels.map { CGSize(width: min($0.width, limit), height: min($0.height, limit)) }
                ?? CGSize(width: limit, height: limit)
            return ImageRequest(id: id, image: {
                guard let image = try await SavedPhotosLibrary.image(item, pixels: pixels, fit: true, network: true)
                else { throw SavedPhotosMediaError.unavailable }
                return ImageContainer(image: image)
            }, priority: priority, options: [.disableDiskCache])
        }
        #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-ui-testing-signed-in") {
                let data = PreviewMediaFixtures.data(
                    for: descriptor.assetID,
                    derivative: descriptor.derivative
                )
                let delaysFullSize = descriptor.derivative == .fullSize
                    && ProcessInfo.processInfo.arguments.contains(
                        "-ui-testing-delay-full-size"
                    )
                let target = descriptor.targetPixels.map { "\($0.width)x\($0.height)" } ?? "source"
                var request = ImageRequest(
                    id: "ui-fixture-\(descriptor.assetID)-\(descriptor.derivative.rawValue)-\(target)",
                    data: {
                        if delaysFullSize {
                            try await Task.sleep(for: .seconds(2))
                        }
                        return data
                    }
                )
                request.priority = priority
                return request
            }
        #endif
        if preferPhotos, let local = localPhotoImageRequest(for: descriptor, priority: priority, useSavedPhotos: useSavedPhotos, isSpeculative: isSpeculative) {
            return local
        }
        var trace: TimelineContentTrace?
        if descriptor.derivative == .thumbnail,
           var pendingTrace = pendingTimelineContentTrace,
           pendingTrace.requestedAssetID == nil
        {
            pendingTrace.requestedAssetID = descriptor.assetID
            pendingTimelineContentTrace = pendingTrace
            Self.logger.info(
                "First active thumbnail request created content=\(pendingTrace.name, privacy: .public) asset=\(descriptor.assetID.prefix(8), privacy: .private) elapsedMs=\(Self.elapsedMilliseconds(since: pendingTrace.startedAt))"
            )
            trace = pendingTrace
        }
        if let scope, let fileURL = managedThumbnailURL(for: descriptor) {
            if let trace {
                Self.logger.info(
                    "First active thumbnail source resolved content=\(trace.name, privacy: .public) source=local elapsedMs=\(Self.elapsedMilliseconds(since: trace.startedAt))"
                )
            }
            let request = managedThumbnailRequest(for: descriptor, scope: scope, fileURL: fileURL, priority: priority, trace: trace)
            registerExportRequest(request, descriptor: descriptor)
            return request
        }
        if useSavedPhotos, let scope, let pipeline,
           let tier = MediaExportTier.allCases.first(where: { $0.derivative == descriptor.derivative }),
           exports.savedReceipt(assetID: descriptor.assetID, revision: descriptor.updatedAt, tier: tier,
                                requiredSourceMode: tier.requiredDisplaySourceMode) != nil
        {
            let remote = imageRequest(for: descriptor, priority: priority, useSavedPhotos: false, useLocalPhotos: false)
            let exports = exports
            var request = ImageRequest(id: "saved-photos|" + Self.displayCacheKey(for: descriptor, scope: scope), data: {
                if let data = try await exports.localImageData(assetID: descriptor.assetID, revision: descriptor.updatedAt, tier: tier,
                                                               requiredSourceMode: tier.requiredDisplaySourceMode)
                {
                    guard await self.scope == scope else { throw CancellationError() }
                    return data
                }
                try Task.checkCancellation()
                guard await self.scope == scope else { throw CancellationError() }
                guard let remote else { throw URLError(.resourceUnavailable) }
                return try await pipeline.data(for: remote).0
            })
            // The fallback enters this pipeline's normal data-loading queue.
            // Do not hold one of its slots while waiting for that child task.
            request.options.insert(.skipDataLoadingQueue)
            if let pixels = descriptor.targetPixels {
                request.thumbnail = .init(size: .init(width: pixels.width, height: pixels.height), unit: .pixels,
                                          contentMode: descriptor.derivative == .thumbnail ? .aspectFill : .aspectFit)
            }
            request.priority = priority
            registerExportRequest(request, descriptor: descriptor)
            return request
        }
        guard let scope, let session else { return nil }
        let isCacheOnly = activeAPIURL == nil
        guard !isCacheOnly || descriptor.derivative == .thumbnail,
              let url = Self.mediaURL(for: descriptor, apiURL: activeAPIURL ?? session.apiURL)
        else { return nil }
        if let trace {
            Self.logger.info(
                "First active thumbnail source resolved content=\(trace.name, privacy: .public) source=\(isCacheOnly ? "cache-only" : "remote", privacy: .public) elapsedMs=\(Self.elapsedMilliseconds(since: trace.startedAt))"
            )
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")
        var request = ImageRequest(urlRequest: urlRequest)
        request.imageID = Self.displayCacheKey(for: descriptor, scope: scope)
        if isCacheOnly {
            // A saved URL supplies request identity, not permission to connect.
            // Nuke checks both cache layers before rejecting a cache-only miss.
            // Removing this option on route activation also reloads LazyImage.
            request.options.insert(.returnCacheDataDontLoad)
        }
        request.priority = priority
        if let pixels = descriptor.targetPixels {
            request.thumbnail = .init(
                size: .init(width: pixels.width, height: pixels.height),
                unit: .pixels,
                contentMode: descriptor.derivative == .thumbnail ? .aspectFill : .aspectFit
            )
        }
        registerExportRequest(request, descriptor: descriptor)
        return request
    }

    #if DEBUG
        /// Explicit live probe: a cold pipeline with memory reads disabled and networking
        /// forbidden must still decode the real server-only thumbnail from disk.
        func probeServerOnlyThumbnailCache(_ descriptor: MediaRequestDescriptor) async -> Bool {
            await probeServerOnlyThumbnailDiskResult(descriptor).route != nil
        }

        private func probeServerOnlyThumbnailDiskResult(_ descriptor: MediaRequestDescriptor) async -> ThumbnailDiskProbeResult {
            guard let scope, let owner = pipeline, let disk = owner.configuration.dataCache,
                  let id = UUID(uuidString: descriptor.assetID) else { return .failed("thumbnailPipelineUnavailable") }
            guard localMediaMatches.sourcePolicyReady else { return .failed("sourcePolicyPending") }
            guard localMediaMatches.permitsImmichFallback(assetID: descriptor.assetID, revision: descriptor.updatedAt) else { return .failed("immichFallbackNotPermitted") }
            guard var request = makeImageRequest(for: descriptor, priority: .normal, useSavedPhotos: false,
                                                 useLocalPhotos: false, bypassConfirmedPhotoPolicy: true) else { return .failed("requestUnavailable") }
            let permission: LocalPhotoLibraryAccess = PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized ? .full : .limited
            do {
                let facts = try await LocalPhotoDisplayReconciliationStore().lookupSourceFacts(assetIDs: [id], scope: scope, access: permission)
                guard self.scope == scope else { return .failed("accountChanged") }
                guard facts.contains(where: { $0.displayRevision == descriptor.updatedAt }) else { return .failed("sourceFactUnavailable") }
                request.options.insert([.returnCacheDataDontLoad, .disableMemoryCacheReads])
                // A second pipeline sharing the same DataCache can read an unflushed staging
                // buffer. Use a new cache instance after the real writer has flushed off MainActor.
                let coldDisk = try await Self.flushedIndependentThumbnailCache(disk)
                guard self.scope == scope else { return .failed("accountChanged") }
                var configuration = owner.configuration
                configuration.imageCache = nil
                configuration.dataCache = coldDisk
                let cold = ImagePipeline(configuration: configuration)
                defer { cold.invalidate() }
                let response = try await cold.imageTask(with: request).response
                guard self.scope == scope else { return .failed("accountChanged") }
                guard response.cacheType == .disk else { return .failed("notDiskResponse") }
                guard response.image.size.width > 0 else { return .failed("emptyDecodedImage") }
                return .init(route: "ImmichDisk", failure: nil)
            } catch { return .init(route: nil, failure: ThumbnailProbeFailure.fields(error)) }
        }

        /// 只核验同账户已接受缩略图的独立磁盘副本；Photos仅做身份/版本元数据检查，绝不读原片或联网补图。
        /// descriptor必须为归一尺寸缩略图；返回实际命中的来源，nil表示未证明可离线读取。
        func probeCohortThumbnailDisk(_ descriptor: MediaRequestDescriptor) async -> String? {
            await probeCohortThumbnailDiskResult(descriptor).route
        }

        func probeCohortThumbnailDiskResult(_ descriptor: MediaRequestDescriptor) async -> ThumbnailDiskProbeResult {
            guard descriptor.derivative == .thumbnail, let scope, let owner = pipeline,
                  let disk = owner.configuration.dataCache else { return .failed("thumbnailPipelineUnavailable") }
            let accountGeneration = management.generation
            do {
                let association = try await localMediaMatches.resolveDisplayAssociation(assetID: descriptor.assetID,
                                                                                        revision: descriptor.updatedAt, using: management)
                try validateLocalMediaContext(scope: scope, accountGeneration: accountGeneration)
                guard let association else {
                    return await probeServerOnlyThumbnailDiskResult(descriptor)
                }
                let lease = try localMediaMatches.beginDisplayRead(association: association, using: management)
                let validate: @MainActor () throws -> Void = {
                    try self.validateLocalMediaContext(scope: scope, accountGeneration: accountGeneration)
                    guard self.localMediaMatches.isDisplayReadCurrent(lease) else { throw CancellationError() }
                }
                guard let version = try await localPhotoReader.prepareThumbnailSourceVersion(for: association.localIdentity,
                                                                                             validateContext: validate) else { return .failed("photoSourceVersionUnavailable") }
                let request = ImageRequest(id: "device-thumbnail-v1|" + Self.displayCacheKey(for: descriptor, scope: scope) + "|" + version,
                                           data: { throw URLError(.resourceUnavailable) })
                let coldDisk = try await Self.flushedIndependentThumbnailCache(disk)
                var configuration = owner.configuration
                configuration.imageCache = nil
                configuration.dataCache = coldDisk
                let cold = ImagePipeline(configuration: configuration)
                defer { cold.invalidate() }
                guard let image = await Self.readDisplayThumbnail(request, pipeline: cold), image.image.size.width > 0 else { return .failed("photoKitDiskMissOrDecodeFailure") }
                try validate()
                try await localMediaMatches.verifyDisplayRead(lease)
                guard try await localPhotoReader.prepareThumbnailSourceVersion(for: association.localIdentity, validateContext: validate) == version else { return .failed("photoSourceVersionChanged") }
                try validate()
                return .init(route: "PhotoKitDisk", failure: nil)
            } catch { return .init(route: nil, failure: ThumbnailProbeFailure.fields(error)) }
        }

        func probeOfflineServerThumbnails(_ descriptors: [MediaRequestDescriptor]) async throws -> [String: Int] {
            guard let session, let disk = pipeline?.configuration.dataCache else { throw CancellationError() }
            _ = try await Self.flushedIndependentThumbnailCache(disk)
            return try await ServerOnlyOfflineAcceptance.run(session: session, descriptors: descriptors)
        }

        var probeGridOriginalReadCount: Int {
            actualPhotosReaderCalls["original", default: 0]
        }

        @concurrent private static func flushedIndependentThumbnailCache(_ disk: any DataCaching) async throws -> any DataCaching {
            try Task.checkCancellation()
            if let disk = disk as? MediaDiskCache {
                return try disk.independentAfterFlush()
            }
            guard let disk = disk as? DataCache else { throw CancellationError() }
            disk.flush()
            try Task.checkCancellation()
            let cold = try DataCache(path: disk.path)
            cold.sizeLimit = disk.sizeLimit
            return cold
        }
    #endif

    /// descriptor限定展示版本/规格；已确认Photos对象使用唯一展示来源，原图需详情入口显式请求。
    private func localPhotoImageRequest(for descriptor: MediaRequestDescriptor, priority: ImageRequest.Priority,
                                        useSavedPhotos: Bool, viewerOriginal: Bool = false, isSpeculative: Bool = false) -> ImageRequest?
    {
        let descriptor = descriptor.bucketedThumbnail
        guard [.thumbnail, .preview, .fullSize].contains(descriptor.derivative) || (viewerOriginal && descriptor.derivative == .original), let scope, let pipeline,
              localMediaMatches.enabled || localMediaMatches.requiresConfirmedPhotoSource else { return nil }
        let association = localMediaMatches.association(assetID: descriptor.assetID, revision: descriptor.updatedAt)
        let knownPhotosIdentity = localMediaMatches.hasLocalPhotoIdentity(assetID: descriptor.assetID, revision: descriptor.updatedAt)
        guard association != nil || localMediaMatches.requiresConfirmedPhotoSource
            || (priority != .low && management.client != nil) else { return nil }
        let accountGeneration = management.generation
        let fallback = makeImageRequest(for: descriptor, priority: priority, useSavedPhotos: useSavedPhotos,
                                        useLocalPhotos: false, bypassConfirmedPhotoPolicy: true)
        let fallbackPipeline = photoFallbackPipeline(for: pipeline)
        // 端点代际变化后生成新请求身份，让视图和Nuke重新执行当前上下文，不能合并到已失效的旧读取。
        let localKey = association.map { "\($0.localIdentity.localIdentifier)|\($0.localIdentity.modificationDate?.timeIntervalSinceReferenceDate ?? 0)" } ?? "resolve-visible"
        // Cell construction only reads an already validated observation cache. A cold request
        // prepares its Photos observation asynchronously, outside the scrolling render path.
        let thumbnailSource: String? = if descriptor.derivative == .thumbnail, let association {
            try? localPhotoReader.cachedThumbnailSourceVersion(for: association.localIdentity) {
                try self.validateLocalMediaContext(scope: scope, accountGeneration: accountGeneration)
            }
        } else {
            nil
        }
        let id = Self.displayCacheKey(for: descriptor, scope: scope) + "|device-current|\(localKey)|context:\(accountGeneration.uuidString)|ready:\(localMediaMatches.sourcePolicyReady)|knownPhotos:\(knownPhotosIdentity)|source:\(thumbnailSource ?? "unchecked")"
        var options: ImageRequest.Options = [.skipDataLoadingQueue, .disableDiskCache]
        if thumbnailSource == nil {
            options.insert(.disableMemoryCacheReads)
        }
        if descriptor.derivative == .thumbnail, isSpeculative,
           knownPhotosIdentity
        {
            // Executed only on the independent, bounded preload pipeline. It shares
            // decoded/disk caches with visible loads without occupying their loading slots.
            recordThumbnailRoute("prefetch.photosEnabled", descriptor: descriptor)
        }
        return ImageRequest(id: id, image: { [weak self] in
            guard let self else { throw CancellationError() }
            return try await readPreferredPhotoImage(association, descriptor: descriptor, scope: scope,
                                                     accountGeneration: accountGeneration, fallback: fallback, pipeline: fallbackPipeline)
        }, priority: priority, options: options)
    }

    /// Nuke的image闭包会持有dataLoadingQueue槽位，skipDataLoadingQueue只作用于data闭包。
    /// 回源使用独立队列、共享原缓存/加载器，避免外层本机请求占满槽位后等待同队列的网络请求。
    private func photoFallbackPipeline(for owner: ImagePipeline) -> ImagePipeline {
        if localPhotoFallbackOwner === owner, let localPhotoFallbackPipeline {
            return localPhotoFallbackPipeline
        }
        localPhotoFallbackPipeline?.invalidate()
        var configuration = owner.configuration
        configuration.dataLoadingQueue = .init(maxConcurrentOperationCount: 4)
        let fallback = ImagePipeline(configuration: configuration)
        localPhotoFallbackOwner = owner; localPhotoFallbackPipeline = fallback
        return fallback
    }

    private func readPreferredPhotoImage(_ saved: LocalMediaAssociation?, descriptor: MediaRequestDescriptor, scope: MediaAccountScope,
                                         accountGeneration: UUID, fallback: ImageRequest?, pipeline: ImagePipeline) async throws -> ImageContainer
    {
        try validateLocalMediaContext(scope: scope, accountGeneration: accountGeneration)
        recordThumbnailRoute(saved == nil ? "request.noSavedAssociation" : "request.savedAssociation", descriptor: descriptor)
        // 先确定是否有Photos对象；远端缓存不能让可见项永久跳过本机关联解析。
        let association: LocalMediaAssociation? = if let saved {
            saved
        } else {
            try await localMediaMatches.resolveDisplayAssociation(assetID: descriptor.assetID, revision: descriptor.updatedAt, using: management)
        }
        try validateLocalMediaContext(scope: scope, accountGeneration: accountGeneration)
        if let association {
            let image = try await readLocalPhotoImage(association, descriptor: descriptor, scope: scope,
                                                      accountGeneration: accountGeneration, fallback: fallback, pipeline: pipeline)
            try validateLocalMediaContext(scope: scope, accountGeneration: accountGeneration)
            // A cold request began before its Photos source observation existed. Publish
            // the verified pixels under the now-prepared key too, so the next cell can
            // synchronously reuse the shared memory cache instead of decoding disk again.
            if descriptor.derivative == .thumbnail,
               let current = localPhotoImageRequest(for: descriptor, priority: .low, useSavedPhotos: false),
               !current.options.contains(.disableMemoryCacheReads)
            {
                self.pipeline?.cache.storeCachedImage(image, for: current, caches: [.memory])
            }
            return image
        }
        if localMediaMatches.requiresConfirmedPhotoSource,
           !localMediaMatches.permitsImmichFallback(assetID: descriptor.assetID, revision: descriptor.updatedAt)
        {
            recordThumbnailRoute("result.photoSourcePending", descriptor: descriptor)
            throw LocalPhotoDisplayEvidencePending.photoSourceNotConfirmed
        }
        recordThumbnailRoute("fallback.noAssociation", descriptor: descriptor)
        guard let fallback else { throw URLError(.resourceUnavailable) }
        let response = try await pipeline.imageTask(with: fallback).response
        recordThumbnailRoute("result.immichWithoutAssociation", descriptor: descriptor)
        try validateLocalMediaContext(scope: scope, accountGeneration: accountGeneration)
        if localMediaMatches.requiresConfirmedPhotoSource,
           !localMediaMatches.permitsImmichFallback(assetID: descriptor.assetID, revision: descriptor.updatedAt)
        {
            throw LocalPhotoDisplayEvidencePending.photoSourceNotConfirmed
        }
        recordMediaOrigin(.immichResource, assetID: descriptor.assetID, revision: descriptor.updatedAt)
        return response.container
    }

    /// 关联/账号代际固定读取身份；存在Photos对象时仅由Photos/iCloud提供，只有对象缺失才回源。
    /// 返回已解码图像，不把当前Photos展示图伪装成可导出的原片字节或备份回执。
    private func readLocalPhotoImage(_ association: LocalMediaAssociation, descriptor: MediaRequestDescriptor,
                                     scope: MediaAccountScope, accountGeneration: UUID,
                                     fallback: ImageRequest?, pipeline: ImagePipeline) async throws -> ImageContainer
    {
        let lease = try localMediaMatches.beginDisplayRead(association: association, using: management)
        let validate: @MainActor () throws -> Void = {
            try self.validateLocalMediaContext(scope: scope, accountGeneration: accountGeneration)
            guard self.localMediaMatches.isDisplayReadCurrent(lease) else { throw CancellationError() }
        }
        try validate()
        let sourceVersion: String? = if descriptor.derivative == .thumbnail {
            if let prepared = try localPhotoReader.cachedThumbnailSourceVersion(for: association.localIdentity, validateContext: validate) {
                prepared
            } else {
                try await localPhotoReader.prepareThumbnailSourceVersion(for: association.localIdentity, validateContext: validate)
            }
        } else {
            nil
        }
        try validate()
        // A prepared source observation already proves object presence. Older injected readers
        // without that capability keep their existing currentIdentity contract.
        let localObject = sourceVersion == nil ? try await localPhotoReader.currentIdentityAsync(for: association.localIdentity, validateContext: validate) : association.localIdentity
        let limit = descriptor.derivative == .thumbnail ? 1024 : descriptor.derivative == .preview ? 2048 : 4096
        let requested = descriptor.targetPixels.map { MediaPixelSize(width: min(limit, $0.width), height: min(limit, $0.height)) }
            ?? MediaPixelSize(width: limit, height: limit)
        let side = max(requested.width, requested.height)
        let bucket = [128, 256, 512, 1024].first { $0 >= side } ?? 1024
        let pixels = descriptor.derivative == .thumbnail ? MediaPixelSize(width: bucket, height: bucket) : requested
        let cacheDescriptor = descriptor.derivative == .thumbnail
            ? MediaRequestDescriptor(assetID: descriptor.assetID, updatedAt: descriptor.updatedAt, derivative: .thumbnail, targetPixels: pixels) : descriptor
        // 旧request可能在创建后才被实际执行；关联已关闭/失效时直接回退，不能再访问Photos。
        if localMediaMatches.isDisplayReadCurrent(lease) {
            let cacheRequest = sourceVersion.map { version in
                ImageRequest(id: "device-thumbnail-v1|" + Self.displayCacheKey(for: cacheDescriptor, scope: scope) + "|" + version,
                             data: { throw URLError(.resourceUnavailable) })
            }
            // 已有精确尺寸缓存继续可读；逐步保存到归一尺寸键，不清空用户缓存。
            let legacyRequest = sourceVersion.map { version in
                ImageRequest(id: "device-thumbnail-v1|" + Self.displayCacheKey(for: descriptor, scope: scope) + "|" + version,
                             data: { throw URLError(.resourceUnavailable) })
            }
            let cached: ImageContainer? = if let cacheRequest, let value = await Self.readDisplayThumbnail(cacheRequest, pipeline: pipeline) {
                value
            } else if let legacyRequest {
                await Self.readDisplayThumbnail(legacyRequest, pipeline: pipeline)
            } else {
                nil
            }
            if let cached {
                try validate()
                try await localMediaMatches.verifyDisplayRead(lease)
                if localMediaMatches.isDisplayReadCurrent(lease),
                   try localPhotoReader.cachedThumbnailSourceVersion(for: association.localIdentity, validateContext: validate) == sourceVersion
                {
                    recordThumbnailRoute("result.validatedPhotoKitDiskCache", descriptor: descriptor)
                    recordMediaOrigin(.devicePhotos, assetID: descriptor.assetID, revision: descriptor.updatedAt)
                    return cached
                }
            }
            recordThumbnailRoute(sourceVersion == nil ? "photoKit.invalidSource" : "photoKit.request", descriptor: descriptor)
            let image: UIImage?
            #if DEBUG
                image = try await LocalPhotoRequestDiagnostics.$imageRequestStarted.withValue({ [weak self] isOriginal in
                    self?.recordActualPhotosReaderCall(for: descriptor, isOriginal: isOriginal)
                }) {
                    try await readMatchedPhotoImage(association.localIdentity, descriptor: descriptor, pixels: pixels, validateContext: validate)
                }
            #else
                image = try await readMatchedPhotoImage(association.localIdentity, descriptor: descriptor, pixels: pixels, validateContext: validate)
            #endif
            if let image, localMediaMatches.isDisplayReadCurrent(lease) {
                try validate()
                let container = await Self.preparedDisplayContainer(ImageContainer(image: image))
                if let cacheRequest,
                   try await localPhotoReader.prepareThumbnailSourceVersion(for: association.localIdentity, validateContext: validate) == sourceVersion
                {
                    await Self.storeDisplayThumbnail(container, request: cacheRequest, pipeline: pipeline)
                    try validate()
                    guard localMediaMatches.isDisplayReadCurrent(lease),
                          try await localPhotoReader.prepareThumbnailSourceVersion(for: association.localIdentity, validateContext: validate) == sourceVersion else { throw CancellationError() }
                }
                try await localMediaMatches.verifyDisplayRead(lease)
                try validate()
                recordThumbnailRoute("result.freshPhotoKit", descriptor: descriptor)
                recordMediaOrigin(.devicePhotos, assetID: descriptor.assetID, revision: descriptor.updatedAt)
                return container
            }
        }
        try validate()
        if localObject != nil {
            recordThumbnailRoute("result.photoKitUnavailableNoImmichFallback", descriptor: descriptor)
            throw URLError(.resourceUnavailable)
        }
        if localMediaMatches.requiresConfirmedPhotoSource {
            recordThumbnailRoute("result.photoSourcePending", descriptor: descriptor)
            throw LocalPhotoDisplayEvidencePending.photoSourceNotConfirmed
        }
        recordThumbnailRoute("fallback.photosObjectAbsent", descriptor: descriptor)
        guard let fallback else { throw URLError(.resourceUnavailable) }
        let response = try await pipeline.imageTask(with: fallback).response
        try validate()
        recordThumbnailRoute("result.immichAfterLocalMiss", descriptor: descriptor)
        recordMediaOrigin(.immichResource, assetID: descriptor.assetID, revision: descriptor.updatedAt)
        return response.container
    }

    private func readMatchedPhotoImage(_ identity: LocalPhotoIdentity, descriptor: MediaRequestDescriptor, pixels: MediaPixelSize,
                                       validateContext: @MainActor () throws -> Void) async throws -> UIImage?
    {
        if descriptor.derivative == .original {
            try await localPhotoReader.original(for: identity, validateContext: validateContext)
        } else if descriptor.derivative == .thumbnail {
            try await localPhotoReader.thumbnail(for: identity, targetPixels: pixels, validateContext: validateContext)
        } else {
            try await localPhotoReader.image(for: identity, targetPixels: pixels, validateContext: validateContext)
        }
    }

    /// 仅缓存展示缩略图；解码/编码和磁盘读取离开主线程，不进入导出manifest或备份完成记录。
    @concurrent private static func readDisplayThumbnail(_ request: ImageRequest, pipeline: ImagePipeline) async -> ImageContainer? {
        guard !Task.isCancelled, let container = pipeline.cache.cachedImage(for: request) else { return nil }
        return await preparedDisplayContainer(container)
    }

    @concurrent private static func preparedDisplayContainer(_ container: ImageContainer) async -> ImageContainer {
        var prepared = container
        prepared.image = container.image.preparingForDisplay() ?? container.image
        return prepared
    }

    @concurrent private static func storeDisplayThumbnail(_ image: ImageContainer, request: ImageRequest, pipeline: ImagePipeline) async {
        guard !Task.isCancelled else { return }
        pipeline.cache.storeCachedImage(image, for: request)
    }

    /// assetID/revision为当前普通视频；仅匹配同版Photos current时返回播放器，nil交给既有缓存/远端路径。
    func localPhotoPlayerItem(assetID: String, revision: Date) async throws -> AVPlayerItem? {
        try Task.checkCancellation()
        guard let scope else { return nil }
        let accountGeneration = management.generation
        let validate: @MainActor () throws -> Void = {
            try self.validateLocalMediaContext(scope: scope, accountGeneration: accountGeneration)
        }
        try validate()
        let saved = localMediaMatches.association(assetID: assetID, revision: revision)
        let association: LocalMediaAssociation? = if let saved {
            saved
        } else if localMediaMatches.requiresConfirmedPhotoSource {
            try await localMediaMatches.resolveDisplayAssociation(assetID: assetID, revision: revision, using: management)
        } else {
            nil
        }
        try validate()
        guard let association else {
            if localMediaMatches.requiresConfirmedPhotoSource,
               !localMediaMatches.permitsImmichFallback(assetID: assetID, revision: revision)
            {
                throw LocalPhotoDisplayEvidencePending.photoSourceNotConfirmed
            }
            return nil
        }
        let localObject = try await localPhotoReader.currentIdentityAsync(for: association.localIdentity, validateContext: validate)
        let item = try await localPhotoReader.playerItem(for: association.localIdentity, validateContext: validate)
        try validate()
        if localObject != nil, item == nil {
            throw URLError(.resourceUnavailable)
        }
        if item == nil, localMediaMatches.requiresConfirmedPhotoSource {
            throw LocalPhotoDisplayEvidencePending.photoSourceNotConfirmed
        }
        guard localMediaMatches.association(assetID: assetID, revision: revision) == association else { return nil }
        if item != nil {
            recordMediaOrigin(.devicePhotos, assetID: assetID, revision: revision)
        }
        return item
    }

    /// stillAssetID/revision绑定当前展示，motionAssetID必须与fresh配对一致；nil才可用既有远端motion，本helper绝不读远端媒体。
    /// targetPixels为本机展示像素，沿用4096单边上限；原片导出、上传或备份完成不属于返回对象的语义。
    /// 先验证远端pair与真实本机motion摘要，再准备current PHLivePhoto并重新确认pair；取消/换号/端点失效必须抛出。
    func localLivePhoto(stillAssetID: String, revision: Date, motionAssetID: String, targetPixels: MediaPixelSize) async throws -> PHLivePhoto? {
        try Task.checkCancellation()
        guard savedPhotosLibrary == nil, let scope, let motionID = UUID(uuidString: motionAssetID),
              let association = localMediaMatches.association(assetID: stillAssetID, revision: revision),
              association.localIdentity.mediaKind == .livePhoto else { return nil }
        let remote: any LocalMediaMatchingReading
        if let localLivePhotoRemote {
            remote = localLivePhotoRemote
        } else if let client = management.client {
            remote = client
        } else {
            return nil
        }
        let accountGeneration = management.generation
        let validate: @MainActor () throws -> Void = {
            try self.validateLocalMediaContext(scope: scope, accountGeneration: accountGeneration)
        }
        let currentAssociation: @MainActor () -> Bool = {
            self.localMediaMatches.association(assetID: stillAssetID, revision: revision) == association
        }
        do {
            try validate()
            let still = try await remote.localMediaAsset(stillAssetID)
            try validate()
            guard currentAssociation() else { return nil }
            let motion = try await remote.localMediaAsset(motionAssetID)
            try validate()
            guard currentAssociation(), let before = LocalLivePhotoRemotePair.verified(still: still, motion: motion, association: association,
                                                                                       ownerID: scope.userID, expectedMotionID: motionID) else { return nil }
            // still元数据关联不能替代motion证明；只接受reader实际读完的同源pairedVideo摘要。
            let proof = try await localLivePhotoReader.motionProof(for: association.localIdentity, validateContext: validate)
            try validate()
            guard currentAssociation(), let proof, proof.source.identity == association.localIdentity,
                  proof.digest.sha1Base64 == before.motionChecksum else { return nil }
            let pixels = MediaPixelSize(width: min(4096, targetPixels.width), height: min(4096, targetPixels.height))
            let native = try await localLivePhotoReader.livePhoto(for: association.localIdentity, targetPixels: pixels, matching: proof.source, validateContext: validate)
            try validate()
            guard currentAssociation(), let native else { return nil }
            // native准备跨越异步边界；重新读取两个对象，不能沿用可能已重配/编辑/离线的初始pair。
            let finalStill = try await remote.localMediaAsset(stillAssetID)
            try validate()
            guard currentAssociation() else { return nil }
            let finalMotion = try await remote.localMediaAsset(motionAssetID)
            try validate()
            guard currentAssociation(), LocalLivePhotoRemotePair.verified(still: finalStill, motion: finalMotion, association: association,
                                                                          ownerID: scope.userID, expectedMotionID: motionID) == before else { return nil }
            recordMediaOrigin(.devicePhotos, assetID: stillAssetID, revision: revision)
            return native
        } catch {
            // 当前合法账号的metadata/本机不足可回源；Task或已退休上下文绝不能借nil继续旧账号网络路径。
            try validate()
            if error is CancellationError {
                throw error
            }
            if case LibraryWriteError.changedAccount = error {
                throw CancellationError()
            }
            return nil
        }
    }

    /// 每次await前后保持账号/端点代际；失效抛取消避免旧账户回源，本机权限/版本变化另按local miss处理。
    private func validateLocalMediaContext(scope: MediaAccountScope, accountGeneration: UUID) throws {
        try Task.checkCancellation()
        guard self.scope == scope, management.generation == accountGeneration
        else { throw CancellationError() }
    }

    /// 只保留有限最近读取来源，不记录私人文件名/Photos标识或网络凭据。
    private func recordMediaOrigin(_ origin: MediaReadOrigin, assetID: String, revision: Date) {
        let box = mediaReadOriginBox(for: .init(assetID: assetID, revision: revision))
        guard !box.retired, box.value != origin else { return }
        box.value = origin
    }

    private func mediaReadOriginBox(for key: MediaReadOriginKey) -> MediaReadOriginBox {
        mediaReadOriginClock &+= 1
        if let box = mediaReadOrigins[key] {
            box.lastUse = mediaReadOriginClock
            return box
        }
        let evicted = if mediaReadOrigins.count >= 256,
                         let oldest = mediaReadOrigins.min(by: { $0.value.lastUse < $1.value.lastUse })?.key
        {
            mediaReadOrigins.removeValue(forKey: oldest)
        } else {
            nil as MediaReadOriginBox?
        }
        let box = MediaReadOriginBox(lastUse: mediaReadOriginClock)
        mediaReadOrigins[key] = box
        // Revoke the old observed box too; dropping a dictionary reference alone cannot notify it.
        evicted?.retire()
        return box
    }

    private func clearMediaReadOrigins() {
        let retired = Array(mediaReadOrigins.values)
        mediaReadOrigins.removeAll(keepingCapacity: true)
        mediaReadOriginClock = 0
        for box in retired {
            box.retire()
        }
    }

    /// 返回该版本最近实际选用的来源；nil代表尚未经过本机匹配路径，不能推断是否产生网络流量。
    func mediaReadOrigin(assetID: String, revision: Date) -> MediaReadOrigin? {
        guard localMediaMatches.association(assetID: assetID, revision: revision) != nil else { return nil }
        let box = mediaReadOriginBox(for: .init(assetID: assetID, revision: revision))
        return box.retired ? nil : box.value
    }

    /// 视频播放选定路径可覆盖先前poster来源；Immich缓存和流属于同一资源来源，不代表已传输字节。
    func recordVideoMediaOrigin(_ origin: MediaReadOrigin, assetID: String, revision: Date) {
        recordMediaOrigin(origin, assetID: assetID, revision: revision)
    }

    /// assetID/revision标识当前资产，sourceVersion固定原片校验和与版本，targetPixels只限制预览解码尺寸。
    /// 返回明确edited=false且与普通/已编辑缓存隔离的请求；无当前验证路由或本地照片模式时返回nil。
    /// 请求仍由既有受限pipeline执行，不复用SavedPhotos、不注册下载回执、不写原图或扩大网络权限。
    func uneditedEditorPreviewRequest(assetID: String, revision: Date, sourceVersion: String,
                                      targetPixels: MediaPixelSize) -> ImageRequest?
    {
        guard savedPhotosLibrary == nil, UUID(uuidString: assetID) != nil,
              !sourceVersion.isEmpty, let scope, let session, let activeAPIURL else { return nil }
        let descriptor = MediaRequestDescriptor(assetID: assetID, updatedAt: revision, derivative: .preview, targetPixels: targetPixels)
        guard let base = Self.mediaURL(for: descriptor, apiURL: activeAPIURL),
              var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else { return nil }
        components.queryItems = [.init(name: "size", value: "preview"), .init(name: "edited", value: "false")]
        guard let url = components.url else { return nil }
        var urlRequest = URLRequest(url: url)
        urlRequest.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")
        var request = ImageRequest(urlRequest: urlRequest)
        request.imageID = "editor-original|" + descriptor.cacheKey(in: scope) + "|" + sourceVersion
        request.priority = .high
        request.thumbnail = .init(size: .init(width: targetPixels.width, height: targetPixels.height),
                                  unit: .pixels, contentMode: .aspectFit)
        return request
    }

    /// request为实际图片读取身份，descriptor固定导出资产/规格/版本；记录真缓存键，避免新展示误读旧未编辑数据。
    private func registerExportRequest(_ request: ImageRequest, descriptor: MediaRequestDescriptor) {
        let key = "\(descriptor.assetID)|\(descriptor.updatedAt.timeIntervalSince1970)|\(descriptor.derivative.rawValue)"
        guard let scope else { return }
        // 展示派生图改用edited=true之后，导出回执须记实际请求身份；不能误读同revision的旧未编辑缓存。
        let id = request.imageID ?? descriptor.cacheKey(in: scope)
        // Nuke stores original response bytes without thumbnail/processors,
        // while its public cache API can also store an encoded Thumbnail.
        // Only Thumbnail may use that variant: never substitute processed
        // pixels for Original, Full, or the server's Preview file.
        let actualKey = descriptor.derivative == .thumbnail ? pipeline?.cache.makeDataCacheKey(for: request) ?? id : id
        let current = exportRequestIDs[key] ?? []
        guard !current.contains(id) || !current.contains(actualKey) else { return }
        var identities = [id]
        if actualKey != id {
            identities.append(actualKey)
        }
        exportRequestIDs[key] = Array((identities + current.filter { !identities.contains($0) }).prefix(8))
        if exportRequestIDs.count > 256, let stale = exportRequestIDs.keys.first(where: { $0 != key }) {
            exportRequestIDs.removeValue(forKey: stale)
        }
        exportManifestSave?.cancel()
        let owner = scope
        exportManifestSave = Task {
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, self.scope == owner, let cache = pipeline?.configuration.dataCache else { return }
            let stored = await exportManifestLoad?.value ?? [:]
            guard !Task.isCancelled, self.scope == owner else { return }
            let recent = Array(exportRequestIDs)
            let older = stored.filter { exportRequestIDs[$0.key] == nil }
            let bounded = Dictionary(uniqueKeysWithValues: (recent + Array(older)).prefix(256).map { ($0.key, $0.value) })
            await Task.detached(priority: .utility) {
                if let data = try? JSONEncoder().encode(bounded) {
                    cache.storeData(data, for: "remmich-export-sources-v1")
                }
            }.value
        }
    }

    /// assetID/revision/tier固定显式导出范围；返回已有同模式原始响应字节，无匹配时nil，不回退旧未编辑键或联网。
    func exportCachedData(assetID: String, revision: Date, tier: MediaExportTier) async -> Data? {
        let managedURL = tier == .thumbnail ? warmedThumbnailURLs[Self.warmedThumbnailKey(assetID: assetID, revision: revision)] : nil
        if let url = managedURL,
           let data = await Task.detached(priority: .utility, operation: { try? Data(contentsOf: url) }).value, !data.isEmpty
        {
            return data
        }
        guard let pipeline, let cache = pipeline.configuration.dataCache else { return nil }
        let key = "\(assetID)|\(revision.timeIntervalSince1970)|\(tier.derivative.rawValue)"
        let stored = await exportManifestLoad?.value ?? [:]
        var seen = Set<String>()
        let identities = ((exportRequestIDs[key] ?? []) + (stored[key] ?? [])).filter {
            Self.isCompatibleExportIdentity($0, tier: tier) && seen.insert($0).inserted
        }
        return await Task.detached(priority: .utility) { () -> Data? in
            for identity in identities {
                if let data = cache.cachedData(for: identity), !data.isEmpty {
                    return data
                }
            }
            return nil
        }.value
    }

    func registeredExportTiers(for asset: TimelineAssetSummary) -> Set<MediaExportTier> {
        guard asset.mediaKind != .video, asset.livePhotoVideoID == nil,
              warmedThumbnailURLs[Self.warmedThumbnailKey(assetID: asset.id, revision: asset.thumbnailRevision)] != nil else { return [] }
        return [.thumbnail]
    }

    /// asset固定菜单范围；仅检查该资产同模式缓存键/文件存在，不解码或联网，实际验证仍在显式保存流程。
    func exportCachedTiers(for asset: TimelineAssetSummary) async -> Set<MediaExportTier> {
        guard let owner = scope else { return [] }
        let cache = pipeline?.configuration.dataCache
        let managed = warmedThumbnailURLs[Self.warmedThumbnailKey(assetID: asset.id, revision: asset.thumbnailRevision)]
        let stored = await exportManifestLoad?.value ?? [:]
        guard scope == owner else { return [] }
        func keys(assetID: String, tier: MediaExportTier) -> [String] {
            let key = "\(assetID)|\(asset.thumbnailRevision.timeIntervalSince1970)|\(tier.derivative.rawValue)"
            var seen = Set<String>()
            return ((exportRequestIDs[key] ?? []) + (stored[key] ?? [])).filter {
                Self.isCompatibleExportIdentity($0, tier: tier) && seen.insert($0).inserted
            }
        }
        let candidates = Dictionary(uniqueKeysWithValues: MediaExportTier.cachedRepresentationChoices(video: asset.mediaKind == .video, live: asset.livePhotoVideoID != nil)
            .map { ($0, keys(assetID: asset.id, tier: $0)) })
        let motionKeys = asset.livePhotoVideoID.map { keys(assetID: $0, tier: .original) }
        let available = await Task.detached(priority: .utility) {
            var result = Set<MediaExportTier>()
            for (tier, ids) in candidates where ids.contains(where: { cache?.containsData(for: $0) == true }) {
                result.insert(tier)
            }
            if let motionKeys {
                if !motionKeys.contains(where: { cache?.containsData(for: $0) == true }) {
                    result.remove(.original)
                }
            } else if asset.mediaKind != .video, let managed, FileManager.default.fileExists(atPath: managed.path) {
                result.insert(.thumbnail)
            }
            return result
        }.value
        guard scope == owner else { return [] }
        return available
    }

    nonisolated static func viewerPreviewDescriptor(
        for asset: TimelineAssetSummary,
        targetPixels: MediaPixelSize
    ) -> MediaRequestDescriptor {
        MediaRequestDescriptor(
            assetID: asset.id,
            updatedAt: asset.thumbnailRevision,
            derivative: .preview,
            targetPixels: targetPixels
        )
    }

    nonisolated static func viewerFullSizeDescriptor(
        for asset: TimelineAssetSummary,
        targetPixels: MediaPixelSize
    ) -> MediaRequestDescriptor {
        MediaRequestDescriptor(
            assetID: asset.id,
            updatedAt: asset.thumbnailRevision,
            derivative: .fullSize,
            targetPixels: targetPixels
        )
    }

    nonisolated static func viewerOriginalDescriptor(
        for asset: TimelineAssetSummary
    ) -> MediaRequestDescriptor {
        MediaRequestDescriptor(
            assetID: asset.id,
            updatedAt: asset.thumbnailRevision,
            derivative: .original,
            targetPixels: nil
        )
    }

    /// 仅当前详情图允许Photos/iCloud原图读取；网格、通用导出和备份不经过这个入口。
    func viewerOriginalRequest(for asset: TimelineAssetSummary) -> ImageRequest? {
        let descriptor = Self.viewerOriginalDescriptor(for: asset)
        if let request = localPhotoImageRequest(for: descriptor, priority: .high, useSavedPhotos: true, viewerOriginal: true) {
            recordMediaRequestFactoryCall(for: descriptor)
            return request
        }
        return imageRequest(for: descriptor, priority: .high)
    }

    /// SVG animation needs source bytes, not the preferred-image request's decoded ImageContainer.
    /// Keep the same source resolution and account fences; a Photos association never falls back to the server here.
    func viewerSVGData(for asset: TimelineAssetSummary) async throws -> Data {
        guard asset.mediaKind == .image, let scope, let pipeline else { throw URLError(.resourceUnavailable) }
        let owner = management.generation
        let association = try await localMediaMatches.resolveDisplayAssociation(assetID: asset.id,
                                                                                revision: asset.thumbnailRevision, using: management)
        try validateLocalMediaContext(scope: scope, accountGeneration: owner)
        guard association == nil,
              !localMediaMatches.requiresConfirmedPhotoSource
              || localMediaMatches.permitsImmichFallback(assetID: asset.id, revision: asset.thumbnailRevision)
        else { throw LocalPhotoDisplayEvidencePending.photoSourceNotConfirmed }
        guard let request = imageRequest(for: Self.viewerOriginalDescriptor(for: asset), priority: .high,
                                         useSavedPhotos: false, useLocalPhotos: false) else { throw URLError(.resourceUnavailable) }
        let bytes = try await pipeline.data(for: request).0
        try validateLocalMediaContext(scope: scope, accountGeneration: owner)
        guard localMediaMatches.association(assetID: asset.id, revision: asset.thumbnailRevision) == nil,
              !localMediaMatches.requiresConfirmedPhotoSource
              || localMediaMatches.permitsImmichFallback(assetID: asset.id, revision: asset.thumbnailRevision)
        else { throw LocalPhotoDisplayEvidencePending.photoSourceNotConfirmed }
        recordMediaOrigin(.immichResource, assetID: asset.id, revision: asset.thumbnailRevision)
        return bytes
    }

    func beginViewerSession(id: UUID) {
        viewerSessionIDs.insert(id)
    }

    func endViewerSession(id: UUID, originalAssets: [TimelineAssetSummary]) {
        guard viewerSessionIDs.remove(id) != nil else { return }
        for asset in originalAssets {
            pendingViewerOriginals[asset.id] = asset
        }
        // An outgoing hero can outlive the next viewer. Its teardown must not
        // cancel that viewer's prefetch or evict media it is still displaying.
        guard viewerSessionIDs.isEmpty else { return }
        cancelViewerPrefetching()
        removeViewerOriginalCache(for: Array(pendingViewerOriginals.values))
        pendingViewerOriginals.removeAll()
        scheduleViewerMotionCleanup()
    }

    private func scheduleViewerMotionCleanup() {
        savedLivePhotoFiles.removeAll()
        guard let downloadService else { return }
        let previous = viewerMotionCleanup
        viewerMotionCleanup = Task {
            await previous?.value
            await downloadService.removeViewerSessionDownloads()
        }
    }

    func removeViewerOriginalCache(for assets: [TimelineAssetSummary]) {
        guard let pipeline else { return }
        var removedCount = 0
        for asset in assets {
            guard let request = imageRequest(
                for: Self.viewerOriginalDescriptor(for: asset)
            ) else { continue }
            pipeline.cache.removeCachedImage(
                for: request,
                caches: [.memory, .disk]
            )
            removedCount += 1
        }
        if removedCount > 0 {
            Self.logger.info(
                "Viewer original cache cleared assets=\(removedCount)"
            )
        }
    }

    func cachedViewerPreview(
        for asset: TimelineAssetSummary,
        targetPixels: MediaPixelSize
    ) -> ViewerPreviewCacheEntry? {
        guard let pipeline,
              let request = imageRequest(for: Self.viewerPreviewDescriptor(
                  for: asset,
                  targetPixels: targetPixels
              )),
              let container = pipeline.cache.cachedImage(for: request, caches: [.memory])
        else { return nil }
        return ViewerPreviewCacheEntry(
            image: container.image,
            isFinal: !container.isPreview
        )
    }

    func cachedViewerTransitionImage(
        for asset: TimelineAssetSummary,
        targetPixels: MediaPixelSize
    ) -> UIImage? {
        cachedViewerPreview(for: asset, targetPixels: targetPixels)?.image
    }

    func viewerThumbnailFallbackRequest(
        for asset: TimelineAssetSummary,
        targetPixels: MediaPixelSize
    ) -> ImageRequest? {
        if savedPhotosLibrary != nil {
            return imageRequest(for: Self.thumbnailDescriptor(for: asset, targetPixels: targetPixels), priority: .high)
        }
        #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-ui-testing-signed-in") {
                let data = PreviewMediaFixtures.data(for: asset.id)
                var request = ImageRequest(id: "ui-fixture-viewer-fallback-\(asset.id)", data: { data })
                request.thumbnail = .init(
                    size: .init(width: targetPixels.width, height: targetPixels.height),
                    unit: .pixels,
                    contentMode: .aspectFit
                )
                return request
            }
        #endif
        guard let scope,
              let fileURL = warmedThumbnailURLs[Self.warmedThumbnailKey(
                  assetID: asset.id,
                  revision: asset.thumbnailRevision
              )],
              FileManager.default.fileExists(atPath: fileURL.path)
        else { return nil }
        var request = ImageRequest(
            id: "\(scope.cacheNamespace):viewer-thumbnail-fallback:\(asset.id):\(asset.thumbnailRevision.ISO8601Format())",
            data: { try Data(contentsOf: fileURL) }
        )
        request.thumbnail = .init(
            size: .init(width: targetPixels.width, height: targetPixels.height),
            unit: .pixels,
            contentMode: .aspectFit
        )
        request.options.insert(.disableDiskCache)
        request.priority = .high
        return request
    }

    func viewerThumbnailFallbackByteCount(for asset: TimelineAssetSummary) -> Int? {
        guard let fileURL = warmedThumbnailURLs[Self.warmedThumbnailKey(
                  assetID: asset.id,
                  revision: asset.thumbnailRevision
              )],
              let byteCount = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              byteCount > 0
        else { return nil }
        return byteCount
    }

    func profileImageRequest(targetPixels: Int) -> ImageRequest? {
        #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-ui-testing-signed-in") {
                let data = PreviewMediaFixtures.data(for: "avatar-0")
                return ImageRequest(id: "ui-fixture-avatar", data: { data })
            }
        #endif
        guard let scope, let session, let cachedProfileImageURL else { return nil }
        var request = ImageRequest(
            id: "\(scope.cacheNamespace):profile:\(session.userID):\(profileImageCacheRevision)",
            data: { try Data(contentsOf: cachedProfileImageURL) }
        )
        request.thumbnail = .init(
            size: .init(width: targetPixels, height: targetPixels),
            unit: .pixels,
            contentMode: .aspectFill
        )
        return request
    }

    func personThumbnailRequest(_ person: LibraryPerson, pixels: Int) -> ImageRequest? {
        directoryPortraitRequest(components: ["people", person.id, "thumbnail"],
                                 id: "person:\(person.id)", revision: person.updatedAt, pixels: pixels)
    }

    func partnerProfileRequest(_ partner: LibraryPartner, pixels: Int) -> ImageRequest? {
        guard partner.hasProfileImage else { return nil }
        return directoryPortraitRequest(components: ["users", partner.id, "profile-image"],
                                        id: "partner:\(partner.id)", revision: partner.profileChangedAt, pixels: pixels)
    }

    private func directoryPortraitRequest(components: [String], id: String, revision: Date, pixels: Int) -> ImageRequest? {
        guard let scope, let session else { return nil }
        let endpoint = activeAPIURL ?? session.apiURL
        let url = components.reduce(endpoint) { $0.appending(component: $1) }
        var urlRequest = URLRequest(url: url)
        urlRequest.setValue("Bearer \(session.accessToken)", forHTTPHeaderField: "Authorization")
        var request = ImageRequest(urlRequest: urlRequest)
        request.imageID = "\(scope.cacheNamespace):\(id):\(revision.timeIntervalSinceReferenceDate)"
        if activeAPIURL == nil {
            request.options.insert(.returnCacheDataDontLoad)
        }
        request.thumbnail = .init(size: .init(width: pixels, height: pixels), unit: .pixels, contentMode: .aspectFill)
        return request
    }

    /// descriptor是当前展示版本；普通ISO索引可能同秒碰撞，必须继续核对精确版本文件名。
    /// 返回当前版本manifest文件或nil；不匹配沿既有缓存/远端回退，禁止把旧字节注册成新身份。
    private func registeredThumbnailURL(for descriptor: MediaRequestDescriptor) -> URL? {
        guard descriptor.derivative == .thumbnail,
              let url = warmedThumbnailURLs[Self.warmedThumbnailKey(assetID: descriptor.assetID, revision: descriptor.updatedAt)],
              url.lastPathComponent == LibraryThumbnailCache.displayThumbnailFilename(assetID: descriptor.assetID, updatedAt: descriptor.updatedAt)
        else { return nil }
        return url
    }

    private func managedThumbnailURL(for descriptor: MediaRequestDescriptor) -> URL? {
        guard let url = registeredThumbnailURL(for: descriptor),
              FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    /// descriptor/scope为已验证展示记录，fileURL由新版缩略图manifest提供，priority/trace保留现有调度与诊断。
    /// 返回独立edited缓存身份的本地读取；不自行声称旧无模式文件是编辑结果。
    private func managedThumbnailRequest(for descriptor: MediaRequestDescriptor, scope: MediaAccountScope, fileURL: URL,
                                         priority: ImageRequest.Priority, trace: TimelineContentTrace? = nil) -> ImageRequest
    {
        var request = ImageRequest(
            id: Self.displayCacheKey(for: descriptor, scope: scope),
            data: {
                if let trace {
                    Self.logger.info(
                        "First active thumbnail file read started content=\(trace.name, privacy: .public) elapsedMs=\(Self.elapsedMilliseconds(since: trace.startedAt))"
                    )
                }
                let data = try Data(contentsOf: fileURL)
                if let trace {
                    Self.logger.info(
                        "First active thumbnail file read finished content=\(trace.name, privacy: .public) bytes=\(data.count) elapsedMs=\(Self.elapsedMilliseconds(since: trace.startedAt))"
                    )
                }
                return data
            },
            priority: priority,
            // Keep decoded memory caching. The managed file is the disk copy.
            options: [.disableDiskCache]
        )
        if let pixels = descriptor.targetPixels {
            request.thumbnail = .init(size: .init(width: pixels.width, height: pixels.height), unit: .pixels, contentMode: .aspectFill)
        }
        return request
    }

    func prefetchManagedThumbnails(_ descriptors: [MediaRequestDescriptor]) async {
        guard let prefetcher, let scope else { return }
        let candidates = descriptors.compactMap { descriptor in
            registeredThumbnailURL(for: descriptor).map { (descriptor, $0) }
        }
        let available = await Self.existingThumbnailFiles(candidates)
        guard !Task.isCancelled, self.scope == scope, self.prefetcher === prefetcher else { return }
        prefetcher.priority = .normal
        let requests = available.map { descriptor, fileURL in
            managedThumbnailRequest(for: descriptor, scope: scope, fileURL: fileURL, priority: .normal)
        }
        prefetcher.startPrefetching(with: requests)
    }

    @concurrent
    private nonisolated static func existingThumbnailFiles(
        _ candidates: [(MediaRequestDescriptor, URL)]
    ) async -> [(MediaRequestDescriptor, URL)] {
        candidates.filter { FileManager.default.fileExists(atPath: $0.1.path) }
    }

    func updatePrefetch(_ descriptors: [MediaRequestDescriptor]) {
        prefetcher?.stopPrefetching()
        prefetcher?.priority = .low
        let requests = descriptors.compactMap { imageRequest(for: $0, priority: .low) }
        prefetcher?.startPrefetching(with: requests)
    }

    func updatePrefetch(
        all descriptors: [MediaRequestDescriptor],
        visibleRange: Range<Int>,
        radius: Int = 24
    ) {
        guard !descriptors.isEmpty else {
            cancelPrefetching()
            return
        }
        let lower = max(0, visibleRange.lowerBound - max(0, radius))
        let upper = min(descriptors.count, visibleRange.upperBound + max(0, radius))
        guard lower < upper else {
            cancelPrefetching()
            return
        }
        updatePrefetch(Array(descriptors[lower ..< upper]))
    }

    func cancelPrefetching() {
        prefetcher?.stopPrefetching()
    }

    func updateViewerPrefetch(_ descriptors: [MediaRequestDescriptor]) {
        let desired = descriptors.compactMap { descriptor -> (MediaRequestDescriptor, ImageRequest)? in
            imageRequest(for: descriptor).map { (descriptor, $0) }
        }
        let desiredDescriptors = Set(desired.map(\.0))
        let previousDescriptors = Set(viewerPrefetchRequests.keys)
        let removedRequests = viewerPrefetchRequests
            .filter { !desiredDescriptors.contains($0.key) }
            .map(\.value)
        let addedRequests = desired
            .filter { !previousDescriptors.contains($0.0) }
            .map(\.1)

        if !removedRequests.isEmpty {
            viewerPrefetcher?.stopPrefetching(with: removedRequests)
        }
        if !addedRequests.isEmpty {
            viewerPrefetcher?.startPrefetching(with: addedRequests)
        }
        viewerPrefetchRequests = Dictionary(uniqueKeysWithValues: desired)
    }

    func cancelViewerPrefetching() {
        viewerPrefetcher?.stopPrefetching()
        viewerPrefetchRequests.removeAll()
    }

    func registerWarmedThumbnails(_ thumbnails: [LibraryThumbnailCache.AvailableThumbnail], replacing: Bool = true) {
        let urls = Dictionary(uniqueKeysWithValues: thumbnails.map {
            ("\($0.assetID)|\($0.sourceRevision)", $0.fileURL)
        })
        if replacing {
            warmedThumbnailURLs = urls
        } else {
            warmedThumbnailURLs.merge(urls) { _, new in new }
        }
        thumbnailInventoryRevision &+= 1
    }

    func clearRegisteredWarmedThumbnails() {
        warmedThumbnailURLs.removeAll()
        thumbnailInventoryRevision &+= 1
    }

    func updateTimelineResidency(_ plan: TimelineResidencyPlan, targetPixels: MediaPixelSize) {
        lastTimelinePlan = plan
        lastTimelineTargetPixels = targetPixels
        residencyLoadTask?.cancel()
        residencyPreloadGeneration += 1
        let generation = residencyPreloadGeneration
        let scopeGeneration = residencyScopeGeneration
        let residency = timelineResidency
        let warm = Self.sourceWarmupAssets(in: plan).map { Self.thumbnailDescriptor(for: $0, targetPixels: targetPixels) }
        residencyLoadTask = Task { [weak self] in
            await residency.updatePlan(plan, scopeGeneration: scopeGeneration)
            guard !Task.isCancelled, let self, residencyPreloadGeneration == generation else { return }
            try? await localMediaMatches.warmDisplaySources(warm, using: management)
        }
        guard let pipeline, let scope else { cancelThumbnailPreloading(); return }
        let keys = Self.preloadAssets(in: plan).map { Self.thumbnailDescriptor(for: $0, targetPixels: targetPixels) }
        thumbnailPreheatDesired = Set(keys)
        thumbnailPreheatPending.formIntersection(thumbnailPreheatDesired)
        thumbnailPreheatRetryCounts = thumbnailPreheatRetryCounts.filter { thumbnailPreheatDesired.contains($0.key) }
        // At most two speculative consumers share the visible pipeline's six loading
        // slots. Nuke coalesces equal current-source requests and raises visible priority.
        thumbnailPreloader.update(keys, operation: { [weak self] descriptor in
            guard let self, !Task.isCancelled, self.scope == scope, self.pipeline === pipeline,
                  residencyScopeGeneration == scopeGeneration else { return false }
            do {
                try await localMediaMatches.warmDisplaySources([descriptor], using: management)
                try Task.checkCancellation()
                guard self.scope == scope, self.pipeline === pipeline,
                      residencyScopeGeneration == scopeGeneration,
                      let request = imageRequest(for: descriptor, priority: .low, isSpeculative: true) else { return false }
                let response = try await pipeline.imageTask(with: request).response
                try Task.checkCancellation()
                guard self.scope == scope, self.pipeline === pipeline,
                      residencyScopeGeneration == scopeGeneration else { return false }
                await residency.retain(response.container, for: descriptor, scopeGeneration: scopeGeneration)
                #if DEBUG
                    if thumbnailPreheatRetryCounts[descriptor, default: 0] > 0 {
                        recordThumbnailRoute("prefetch.recovered.sourcePending", descriptor: descriptor)
                    }
                #endif
                return true
            } catch {
                if Self.isPendingThumbnailSource(error) {
                    schedulePendingThumbnailRetry(descriptor)
                }
                #if DEBUG
                    let category: String = if Task.isCancelled || error is CancellationError {
                        "cancelled"
                    } else if error is LocalPhotoDisplayEvidencePending {
                        "sourcePending"
                    } else if let failure = error as? ImagePipeline.Error {
                        switch failure {
                        case .cancelled: "cancelled"
                        case .dataMissingInCache: "cacheMiss"
                        case let .dataLoadingFailed(underlying):
                            if underlying is LocalPhotoDisplayEvidencePending {
                                "sourcePending"
                            } else if let status = underlying as? DataLoader.Error, case let .statusCodeUnacceptable(code) = status {
                                (500 ... 599).contains(code) ? "http5xx" : "httpOther"
                            } else {
                                "sourceOrTransport"
                            }
                        default: "pipelineOther"
                        }
                    } else {
                        "contextOrSource"
                    }
                    recordThumbnailRoute("prefetch.failure." + category, descriptor: descriptor)
                #endif
                return false
            }
        }, changed: { [weak self] in
            #if DEBUG
                self?.scheduleThumbnailRouteSave()
            #endif
        })
    }

    private nonisolated static func isPendingThumbnailSource(_ error: any Error) -> Bool {
        let evidence = (error as? LocalPhotoDisplayEvidencePending)
            ?? ((error as? ImagePipeline.Error)?.dataLoadingError as? LocalPhotoDisplayEvidencePending)
        return evidence == .photoSourceNotConfirmed
    }

    private func schedulePendingThumbnailRetry(_ descriptor: MediaRequestDescriptor) {
        guard thumbnailPreheatDesired.contains(descriptor), thumbnailPreheatRetryCounts[descriptor, default: 0] < 2 else { return }
        thumbnailPreheatRetryCounts[descriptor, default: 0] += 1
        thumbnailPreheatPending.insert(descriptor)
        guard thumbnailPreheatRetryTask == nil else { return }
        thumbnailPreheatRetryTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            thumbnailPreheatRetryTask = nil
            let keys = thumbnailPreheatPending.intersection(thumbnailPreheatDesired)
            thumbnailPreheatPending.removeAll()
            thumbnailPreloader.retryFailures(keys)
        }
    }

    private func cancelThumbnailPreloading() {
        thumbnailPreheatRetryTask?.cancel()
        thumbnailPreheatRetryTask = nil
        thumbnailPreheatPending.removeAll()
        thumbnailPreheatRetryCounts.removeAll()
        thumbnailPreheatDesired.removeAll()
        thumbnailPreloader.cancelAll()
    }

    func selectionPresence(for asset: TimelineAssetSummary) -> TimelineAssetPresence {
        if let savedPhotosLibrary, savedPhotosLibrary.item(timelineID: asset.id) != nil {
            return .photos
        }
        return .classify(ready: scope != nil && localMediaMatches.enabled && localMediaMatches.sourcePolicyReady,
                         hasPhotosIdentity: localMediaMatches.hasLocalPhotoIdentity(assetID: asset.id, revision: asset.thumbnailRevision),
                         permitsImmichDisplay: localMediaMatches.permitsImmichFallback(assetID: asset.id, revision: asset.thumbnailRevision))
    }

    /// Read only persisted identity facts for visible cells. No original, upload or full scan.
    func prepareSelectionPresence(_ assets: [TimelineAssetSummary]) async {
        let descriptors = Self.sourceWarmupAssets(in: .init(newestAssets: [], viewportAssets: assets, prefetchAssets: []))
            .map { Self.thumbnailDescriptor(for: $0, targetPixels: .init(width: 128, height: 128)) }
        try? await localMediaMatches.warmDisplaySources(descriptors, using: management)
    }

    func retainTimelineThumbnail(
        _ container: ImageContainer,
        descriptor: MediaRequestDescriptor,
        cacheType: ImageResponse.CacheType?
    ) {
        if let trace = pendingTimelineContentTrace,
           trace.requestedAssetID == descriptor.assetID
        {
            pendingTimelineContentTrace = nil
            let dimensions = container.image.cgImage.map { "\($0.width)x\($0.height)" } ?? "unknown"
            Self.logger.info(
                "First active timeline thumbnail loaded content=\(trace.name, privacy: .public) cache=\(Self.describe(cacheType), privacy: .public) elapsedMs=\(Self.elapsedMilliseconds(since: trace.startedAt)) decodedPixels=\(dimensions, privacy: .public)"
            )
        }
        if !didLogFirstTimelineThumbnail,
           let timelinePresentationStartedAt
        {
            didLogFirstTimelineThumbnail = true
            let dimensions = container.image.cgImage.map { "\($0.width)x\($0.height)" } ?? "unknown"
            let startupElapsed = startupTraceStartedAt.map { Self.elapsedMilliseconds(since: $0) } ?? -1
            Self.logger.info(
                "First timeline thumbnail loaded cache=\(Self.describe(cacheType), privacy: .public) elapsedMs=\(Self.elapsedMilliseconds(since: timelinePresentationStartedAt)) startupElapsedMs=\(startupElapsed) decodedPixels=\(dimensions, privacy: .public)"
            )
        }
        let residency = timelineResidency
        let scopeGeneration = residencyScopeGeneration
        Task {
            await residency.retain(
                container,
                for: descriptor,
                scopeGeneration: scopeGeneration
            )
        }
    }

    func downloadURL(assetID: String, derivative: MediaDerivative, endpoint: URL? = nil) -> URL? {
        guard let activeAPIURL = endpoint ?? activeAPIURL else { return nil }
        let descriptor = MediaRequestDescriptor(
            assetID: assetID,
            updatedAt: .distantPast,
            derivative: derivative,
            targetPixels: nil
        )
        return Self.mediaURL(for: descriptor, apiURL: activeAPIURL)
    }

    /// 查询账号/地址绑定的能力，构造本次打开的单会话 HLS URL；旧服务端返回 nil。
    /// - Parameters: assetID 为资产 UUID；playbackID 在同一详情重试前保持稳定。
    /// - Returns: 不触发转码的配置；网络/鉴权故障抛出，不自动转读原片。
    func forkHLSPlayback(assetID: String, playbackID: UUID) async throws -> ForkHLSPlayback? {
        guard UUID(uuidString: assetID) != nil else { throw AuthenticatedVideoStreamError.invalidRequest }
        guard let session, let scope else { throw AuthenticatedVideoStreamError.unauthorized }
        guard let endpoint = activeAPIURL else { throw TimelineReadError.routeUnavailable }
        let owner = management.generation
        let enabled: Bool
        if let cached = hlsCapability, cached.owner == owner, cached.endpoint == endpoint, cached.expires > Date() {
            enabled = cached.enabled
        } else {
            enabled = try await ForkHLSPlayback.supported(baseURL: endpoint, authorization: "Bearer \(session.accessToken)")
            try validateLocalMediaContext(scope: scope, accountGeneration: owner)
            guard activeAPIURL == endpoint else { throw CancellationError() }
            hlsCapability = (owner, endpoint, enabled, Date().addingTimeInterval(60))
        }
        try Task.checkCancellation()
        try validateLocalMediaContext(scope: scope, accountGeneration: owner)
        guard activeAPIURL == endpoint else { throw CancellationError() }
        guard enabled else { return nil }
        return ForkHLSPlayback(stream: .init(assetID: assetID,
                                             url: endpoint.appending(path: "fork/video-playback/\(assetID)/\(playbackID.uuidString.lowercased())/main.m3u8"),
                                             authorization: "Bearer \(session.accessToken)"), assetRoot: endpoint.appending(path: "assets/\(assetID)"))
    }

    /// asset/filename 是已读取的当前详情身份；优先服务端投影，其次只读原片的原生 spherical 标签。
    /// 2:1 仅缩小元数据探测范围，必须有格式描述证据才返回全景；INSV 不进入原片探测。
    func panoramaVideoKind(for asset: TimelineAssetSummary, filename: String) async -> PanoramaVideoKind {
        let known = PanoramaVideoKind.resolve(projection: asset.projectionType, filename: filename)
        guard known == .flat, abs(asset.aspectRatio - 2) < 0.05,
              savedPhotosLibrary == nil, let scope else { return known }
        let owner = management.generation, endpoint = activeAPIURL
        do {
            let original = try AuthenticatedVideoStreamSource.nativeOriginalAsset(
                configuration: videoStreamConfiguration(assetID: asset.id, original: true)
            )
            let kind = await PanoramaVideoMetadata.inspect(original)
            try validateLocalMediaContext(scope: scope, accountGeneration: owner)
            guard activeAPIURL == endpoint else { return .flat }
            return kind
        } catch { return .flat }
    }

    /// 为当前账号构造独立 INSV 流地址；仅构造配置，不查询、不触发拼接。
    /// assetID 必须是服务器资产 UUID；返回绑定当前有效 API 根地址的鉴权配置。
    func insta360StreamConfiguration(assetID: String) throws -> AuthenticatedVideoStreamConfiguration {
        guard UUID(uuidString: assetID) != nil else { throw AuthenticatedVideoStreamError.invalidRequest }
        guard let session, scope != nil else { throw AuthenticatedVideoStreamError.unauthorized }
        guard let endpoint = activeAPIURL else { throw TimelineReadError.routeUnavailable }
        return .init(assetID: assetID,
                     url: endpoint.appending(path: "fork/insta360-preview/\(assetID)/stream/master.m3u8"),
                     authorization: "Bearer \(session.accessToken)")
    }

    func videoStreamConfiguration(
        assetID: String,
        original: Bool = false
    ) throws -> AuthenticatedVideoStreamConfiguration {
        guard UUID(uuidString: assetID) != nil else { throw AuthenticatedVideoStreamError.invalidRequest }
        guard let session else { throw AuthenticatedVideoStreamError.unauthorized }
        // 暂无端点需要显示可重试的连接状态，不能误报成损坏的视频请求。
        guard activeAPIURL != nil else { throw TimelineReadError.routeUnavailable }
        guard let url = downloadURL(assetID: assetID, derivative: original ? .original : .videoPlayback) else {
            throw AuthenticatedVideoStreamError.invalidRequest
        }
        return AuthenticatedVideoStreamConfiguration(
            assetID: assetID,
            url: url,
            authorization: "Bearer \(session.accessToken)"
        )
    }

    /// Short account/endpoint/version-bound transport hint; Photos selection still runs first.
    func prefersOriginalVideoTransport(assetID: String, revision: Date) -> Bool {
        guard scope != nil, let endpoint = activeAPIURL else { return false }
        let key = HLSFallbackKey(assetID: assetID, revision: revision, owner: management.generation, endpoint: endpoint)
        return hlsFallbackUntil[key].map { $0 > Date() } ?? false
    }

    func deferHLSVideoTransport(assetID: String, revision: Date) {
        guard scope != nil, let endpoint = activeAPIURL else { return }
        let now = Date()
        hlsFallbackUntil = hlsFallbackUntil.filter { $0.value > now }
        if hlsFallbackUntil.count >= 64, let oldest = hlsFallbackUntil.min(by: { $0.value < $1.value })?.key {
            hlsFallbackUntil[oldest] = nil
        }
        let key = HLSFallbackKey(assetID: assetID, revision: revision, owner: management.generation, endpoint: endpoint)
        hlsFallbackUntil[key] = now.addingTimeInterval(120)
    }

    func livePhotoPlayerItem(assetID: String) async throws -> AVPlayerItem {
        if let savedPhotosLibrary {
            if let file = savedLivePhotoFiles[assetID] {
                return AVPlayerItem(url: file.url)
            }
            guard let item = savedPhotosLibrary.item(timelineID: assetID), let scope,
                  let resource = PHAssetResource.assetResources(for: item.asset).first(where: { $0.type == .pairedVideo })
            else { throw SavedPhotosMediaError.unavailable }
            let copy = try await SavedPhotosLibrary.copyResource(resource, namespace: scope.cacheNamespace, files: Self.savedPhotosFiles)
            let file = savedLivePhotoFiles[assetID] ?? copy
            savedLivePhotoFiles[assetID] = file
            return AVPlayerItem(url: file.url)
        }
        #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-ui-testing-signed-in") {
                return try AVPlayerItem(url: PreviewMediaFixtures.videoFileURL())
            }
        #endif
        guard let url = downloadURL(assetID: assetID, derivative: .videoPlayback),
              let downloadService
        else { throw MediaDownloadService.DownloadError.invalidResponse }
        // Finish cleanup from the preceding viewer before starting a new
        // motion download, even when openings arrive in adjacent run loops.
        let requestScope = scope
        await viewerMotionCleanup?.value
        try Task.checkCancellation()
        guard scope == requestScope else { throw CancellationError() }
        let media = try await downloadService.viewerSessionDownload(
            cacheKey: "live-photo-\(assetID)",
            from: url,
            fallbackFilename: "\(assetID).mp4"
        )
        return AVPlayerItem(url: media.fileURL)
    }

    func discardViewerLivePhotoMotion(assetID: String) async {
        savedLivePhotoFiles.removeValue(forKey: assetID)
        guard let downloadService else { return }
        await downloadService.removeViewerSessionDownload(
            cacheKey: "live-photo-\(assetID)"
        )
    }

    func removeViewerLivePhotoMotionCache() async {
        savedLivePhotoFiles.removeAll()
        guard let downloadService else { return }
        await downloadService.removeViewerSessionDownloads()
    }

    func playerItemByteCount(_ item: AVPlayerItem) -> Int? {
        guard let fileURL = (item.asset as? AVURLAsset)?.url,
              fileURL.isFileURL,
              let byteCount = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              byteCount > 0
        else { return nil }
        return byteCount
    }

    func prepareShare(_ selection: MediaShareSelection,
                      progress: @escaping @MainActor @Sendable (Int64, Int64) -> Void) async throws -> MediaShareFile
    {
        guard let savedPhotosLibrary else { return try await exports.prepareShare(selection, progress: progress) }
        guard let scope, selection.namespace == scope.cacheNamespace,
              let item = savedPhotosLibrary.item(timelineID: selection.asset.id)
        else { throw SavedPhotosMediaError.unavailable }
        if selection.isVideo || selection.tier == .original {
            guard let resource = SavedPhotosLibrary.primaryResource(for: item) else { throw SavedPhotosMediaError.unavailable }
            return try await SavedPhotosLibrary.copyResource(resource, namespace: scope.cacheNamespace, files: Self.savedPhotosFiles)
        }
        guard let bitmap = selection.image?.cgImage else { throw SavedPhotosMediaError.unavailable }
        let operation = UUID()
        let files = Self.savedPhotosFiles
        let asset = selection.asset
        let captureDate = item.asset.creationDate
        let job = MediaExportJob(id: operation, assetID: asset.id, revision: asset.thumbnailRevision,
                                 capturedAt: captureDate ?? .distantPast, localOffsetHours: SavedPhotosDate.offsetHours(for: captureDate),
                                 video: false, motionID: nil, tier: selection.tier,
                                 metadata: .init(assetID: asset.id, detail: selection.detail))
        let directory = try await files.directory(namespace: scope.cacheNamespace, job: operation)
        do {
            let url = try await files.prepareSharedImage(data: nil, image: bitmap, orientation: selection.imageOrientation,
                                                         directory: directory, job: job)
            try Task.checkCancellation()
            return MediaShareFile(url: url, directory: directory, files: files)
        } catch {
            await files.remove(directory)
            throw error
        }
    }

    func releasePlayerItem(_ item: AVPlayerItem) {
        guard let fileURL = (item.asset as? AVURLAsset)?.url,
              fileURL.isFileURL,
              let downloadService
        else { return }
        Task { await downloadService.removeTemporaryDownload(at: fileURL) }
    }

    func handleMemoryPressure() {
        cancelThumbnailPreloading()
        Self.logger.notice("Memory warning received; purging decoded media caches")
        pipeline?.cache.removeAll(caches: .memory)
        prefetcher?.stopPrefetching()
        cancelViewerPrefetching()
        residencyLoadTask?.cancel()
        let residency = timelineResidency
        Task { await residency.handleMemoryPressure() }
    }

    func handleBackgroundTransition() {
        cancelThumbnailPreloading()
        localMediaMatches.suspendFullLibraryMatching()
        localMediaMatches.pauseCompletedAssociationRecovery()
        photoBackups.automaticConditionsChanged(using: management, scope: scope, active: false)
        photoBackupAlbumAutomation.conditionsChanged(using: management, scope: scope, active: false)
        Self.logger.info("App backgrounded; cancelling preload and releasing timeline pins")
        prefetcher?.stopPrefetching()
        cancelViewerPrefetching()
        residencyLoadTask?.cancel()
        let residency = timelineResidency
        Task { await residency.handleBackgroundTransition() }
    }

    func handleForegroundTransition() {
        localMediaMatches.resumeCompletedAssociationRecovery()
        localMediaMatches.restoreAndRefresh(using: management, scope: scope)
        localMediaMatches.resumeFullLibraryMatching(using: management, userInitiated: false)
        guard let targetPixels = lastTimelineTargetPixels else { return }
        Self.logger.info("App foregrounded; rebuilding timeline residency")
        updateTimelineResidency(lastTimelinePlan, targetPixels: targetPixels)
    }

    func clearAll() {
        cancelThumbnailPreloading()
        localPhotoFallbackPipeline?.invalidate()
        localPhotoFallbackPipeline = nil; localPhotoFallbackOwner = nil
        management.configure(session: nil, endpoint: nil)
        localSearch.configure(scope: nil, client: nil, owner: management.generation)
        // 换号先撤销旧scope，但前台事实由scene生命周期维护；新账号配置后仍须能读取其独立开关。
        photoBackups.automaticConditionsChanged(using: management, scope: nil)
        photoBackupAlbumAutomation.conditionsChanged(using: management, scope: nil)
        localMediaMatches.configure(using: management, scope: nil)
        clearMediaReadOrigins()
        resumeOpeningPhotosHydration()
        exports.reset()
        exportManifestSave?.cancel()
        exportManifestLoad?.cancel()
        exportRequestIDs.removeAll()
        viewerSessionIDs.removeAll()
        pendingViewerOriginals.removeAll()
        viewerMotionCleanup = nil
        profileImageCacheTask?.cancel()
        prefetcher?.stopPrefetching()
        cancelViewerPrefetching()
        residencyLoadTask?.cancel()
        pipeline?.cache.removeAll()
        if let downloadService {
            Task { await downloadService.removeTemporaryDownloads() }
        }
        pipeline = nil
        prefetcher = nil
        viewerPrefetcher = nil
        downloadService = nil
        playbackSessionGeneration = UUID()
        session = nil
        scope = nil
        activeAPIURL = nil
        lastTimelinePlan = .empty
        lastTimelineTargetPixels = nil
        timelinePresentationStartedAt = nil
        didLogFirstTimelineThumbnail = false
        warmedThumbnailURLs.removeAll()
        profileImageCacheTask = nil
        cachedProfileImageURL = nil
        profileImageCacheRevision = 0
        residencyScopeGeneration += 1
        let residency = timelineResidency
        let scopeGeneration = residencyScopeGeneration
        Task { await residency.advance(to: scopeGeneration) }
    }

    func removeProfileImageCache(namespace: String) async {
        if scope?.cacheNamespace == namespace {
            profileImageCacheTask?.cancel()
            profileImageCacheTask = nil
        }
        await profileImageCache.remove(namespace: namespace)
        guard scope?.cacheNamespace == namespace else { return }
        cachedProfileImageURL = nil
        profileImageCacheRevision &+= 1
    }

    private func prepareProfileImageCache(
        scope: MediaAccountScope,
        session: AccountSession,
        endpoint: URL?
    ) {
        profileImageCacheTask?.cancel()
        if let cachedURL = ProfileImageCache.cachedURLIfPresent(namespace: scope.cacheNamespace),
           cachedProfileImageURL != cachedURL
        {
            cachedProfileImageURL = cachedURL
            profileImageCacheRevision &+= 1
            Self.logger.info("Profile image restored from account cache")
        }
        guard let endpoint else { return }
        profileImageCacheTask = Task { [weak self] in
            guard let self else { return }
            let result = await profileImageCache.refresh(
                namespace: scope.cacheNamespace,
                userID: session.userID,
                endpoint: endpoint,
                accessToken: session.accessToken,
                session: profileImageSession
            )
            guard !Task.isCancelled, self.scope == scope else { return }
            switch result {
            case let .stored(url):
                cachedProfileImageURL = url
                profileImageCacheRevision &+= 1
                Self.logger.info("Profile image account cache refreshed")
            case .missing:
                cachedProfileImageURL = nil
                profileImageCacheRevision &+= 1
                Self.logger.info("Profile image unavailable; account cache cleared")
            case let .failed(message):
                Self.logger.notice(
                    "Profile image cache refresh failed; retaining cached image error=\(message, privacy: .public)"
                )
            }
            profileImageCacheTask = nil
        }
    }

    private static func makePipeline(scope: MediaAccountScope, imageDataLoader: (any DataLoading)?,
                                     metric: @escaping @Sendable (VideoNetworkSample) -> Void) -> ImagePipeline
    {
        let startedAt = Date()
        #if DEBUG
            // Keep Nuke's decode/load intervals visible in Instruments so a cold tab-switch
            // stall can be attributed to the exact pipeline stage instead of inferred from
            // aggregate console timings.
            ImagePipeline.Configuration.isSignpostLoggingEnabled = true
        #endif
        let memoryCache = ImageCache(costLimit: 96 * 1024 * 1024, countLimit: 1200)
        memoryCache.ttl = 10 * 60
        let memoryCacheAt = Date()
        let dataCache: (any DataCaching)?
        if let separated = try? MediaDiskCache(scope: scope) {
            dataCache = separated
        } else {
            let legacy = try? DataCache(name: "Remmich.Media.\(scope.cacheNamespace)")
            legacy?.sizeLimit = 512 * 1024 * 1024
            dataCache = legacy
        }
        let dataCacheAt = Date()
        let dataLoader: any DataLoading = imageDataLoader ?? LazyMediaDataLoader {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.urlCache = nil
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            let loader = DataLoader(configuration: configuration)
            loader.delegate = MediaRedirectAuthorizationDelegate(metric: metric)
            loader.prefersIncrementalDelivery = true
            return loader
        }
        var configuration = ImagePipeline.Configuration(dataLoader: dataLoader)
        configuration.imageCache = memoryCache
        configuration.dataCache = dataCache
        configuration.dataCachePolicy = .storeOriginalData
        configuration.isProgressiveDecodingEnabled = true
        configuration.isTaskCoalescingEnabled = true
        let pipeline = ImagePipeline(configuration: configuration)
        Self.logger.info(
            "Media pipeline built memoryCacheMs=\(elapsedMilliseconds(from: startedAt, to: memoryCacheAt)) dataCacheMs=\(elapsedMilliseconds(from: memoryCacheAt, to: dataCacheAt)) pipelineMs=\(elapsedMilliseconds(from: dataCacheAt, to: Date())) totalMs=\(elapsedMilliseconds(since: startedAt))"
        )
        return pipeline
    }

    /// descriptor固定资产、版本与解码规格；远程展示派生图单独命名，旧未编辑响应不能命中新语义。
    /// original/video保持既有身份；本地Photos模式在调用此函数前已独立返回，不改变原片或视频读取。
    private static func displayCacheKey(for descriptor: MediaRequestDescriptor, scope: MediaAccountScope) -> String {
        switch descriptor.derivative {
        case .thumbnail, .preview, .fullSize:
            // 同一秒内编辑提交和派生完成也可能各自更新资源；保留Date精度，不能沿用省略小数的旧身份。
            "server-edited-v1|" + descriptor.cacheKey(in: scope) + "|\(descriptor.updatedAt.timeIntervalSinceReferenceDate)"
        case .original, .videoPlayback: descriptor.cacheKey(in: scope)
        }
    }

    /// identity为既有导出manifest中的键，tier决定是否为展示派生图；旧未编辑键不能为新任务提供已编辑来源。
    /// 明确original/playback保留既有键兼容性，不改变原片下载或回退策略。
    private static func isCompatibleExportIdentity(_ identity: String, tier: MediaExportTier) -> Bool {
        tier.requiredDisplaySourceMode == nil || identity.hasPrefix("server-edited-v1|") || identity.hasPrefix("saved-photos|server-edited-v1|")
    }

    /// descriptor决定官方资源路径及展示规格，apiURL是已验证端点或仅离线身份。
    /// 展示优先已编辑派生图；original/video不附加edited，保留原片下载、分享与回退边界。
    private static func mediaURL(
        for descriptor: MediaRequestDescriptor,
        apiURL: URL
    ) -> URL? {
        let path = switch descriptor.derivative {
        case .thumbnail, .preview, .fullSize:
            "assets/\(descriptor.assetID)/thumbnail"
        case .original:
            "assets/\(descriptor.assetID)/original"
        case .videoPlayback:
            "assets/\(descriptor.assetID)/video/playback"
        }
        var components = URLComponents(
            url: apiURL.appending(path: path),
            resolvingAgainstBaseURL: false
        )
        switch descriptor.derivative {
        case .thumbnail:
            components?.queryItems = [.init(name: "size", value: "thumbnail"), .init(name: "edited", value: "true")]
        case .preview:
            components?.queryItems = [.init(name: "size", value: "preview"), .init(name: "edited", value: "true")]
        case .fullSize:
            components?.queryItems = [.init(name: "size", value: "fullsize"), .init(name: "edited", value: "true")]
        case .original, .videoPlayback:
            break
        }
        return components?.url
    }

    private nonisolated static func thumbnailDescriptor(
        for asset: TimelineAssetSummary,
        targetPixels: MediaPixelSize
    ) -> MediaRequestDescriptor {
        MediaRequestDescriptor(
            assetID: asset.id,
            updatedAt: asset.thumbnailRevision,
            derivative: .thumbnail,
            targetPixels: targetPixels
        )
    }

    private nonisolated static func warmedThumbnailKey(assetID: String, revision: Date) -> String {
        "\(assetID)|\(revision.ISO8601Format())"
    }

    nonisolated static func sourceWarmupAssets(in plan: TimelineResidencyPlan) -> [TimelineAssetSummary] {
        var seen = Set<String>(), selected: [TimelineAssetSummary] = []
        // A stateful lazy Collection predicate is invalid: prefix/index traversal can
        // evaluate it again, changing the collection's indexes and trapping at runtime.
        for asset in plan.viewportAssets + plan.prefetchAssets {
            guard seen.insert(asset.id).inserted else { continue }
            selected.append(asset)
            if selected.count == 128 {
                break
            }
        }
        return selected
    }

    private nonisolated static func preloadAssets(
        in plan: TimelineResidencyPlan
    ) -> [TimelineAssetSummary] {
        var seen = Set<String>()
        return (plan.viewportAssets + plan.prefetchAssets + plan.newestAssets)
            .filter { seen.insert($0.id).inserted }
            .prefix(144)
            .map(\.self)
    }

    private nonisolated static func elapsedMilliseconds(since start: Date) -> Int {
        Int(Date().timeIntervalSince(start) * 1000)
    }

    private nonisolated static func elapsedMilliseconds(from start: Date, to end: Date) -> Int {
        Int(end.timeIntervalSince(start) * 1000)
    }

    private nonisolated static func describe(_ cacheType: ImageResponse.CacheType?) -> String {
        switch cacheType {
        case .memory: "memory"
        case .disk: "disk"
        case nil: "source"
        }
    }

    private struct TimelineContentTrace {
        let name: String
        let startedAt: Date
        var requestedAssetID: String?
    }
}

/// Defers Foundation networking initialization until a request actually needs
/// the network. Warm timeline thumbnails use data closures or Nuke's data cache,
/// so constructing the local-first pipeline must not instantiate URLSession.
final nonisolated class LazyMediaDataLoader: DataLoading, @unchecked Sendable {
    private let lock = NSLock()
    private let makeLoader: @Sendable () -> any DataLoading
    private var loader: (any DataLoading)?

    init(makeLoader: @escaping @Sendable () -> any DataLoading) {
        self.makeLoader = makeLoader
    }

    func loadData(
        with request: URLRequest,
        didReceiveData: @escaping @Sendable (Data, URLResponse) -> Void,
        completion: @escaping @Sendable (Error?) -> Void
    ) -> any Cancellable {
        let loader = lock.withLock {
            if let loader {
                return loader
            }
            let loader = makeLoader()
            self.loader = loader
            return loader
        }
        return loader.loadData(
            with: request,
            didReceiveData: didReceiveData,
            completion: completion
        )
    }
}

/// Restore authorization on media redirects only within the same server
/// origin. URLSession may construct a fresh request without that header.
final nonisolated class MediaRedirectAuthorizationDelegate: NSObject,
    URLSessionTaskDelegate,
    @unchecked Sendable
{
    private let metric: (@Sendable (VideoNetworkSample) -> Void)?

    init(metric: (@Sendable (VideoNetworkSample) -> Void)? = nil) {
        self.metric = metric
    }

    func urlSession(_: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        guard task.countOfBytesReceived >= 65536, let endpoint = task.originalRequest?.url,
              let value = metrics.transactionMetrics.last, value.resourceFetchType == .networkLoad,
              let response = value.response as? HTTPURLResponse, (200 ... 299).contains(response.statusCode),
              let start = value.responseStartDate, let end = value.responseEndDate,
              end.timeIntervalSince(start) >= 0.005, let address = value.remoteAddress else { return }
        metric?(.init(endpoint: endpoint, privatePeer: VideoNetworkSample.isPrivatePeer(address),
                      bitsPerSecond: Double(task.countOfBytesReceived) * 8 / end.timeIntervalSince(start), recordedAt: end))
    }

    func urlSession(
        _: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(Self.redirectRequest(
            originalRequest: task.originalRequest,
            proposedRequest: request
        ))
    }

    nonisolated static func redirectRequest(
        originalRequest: URLRequest?,
        proposedRequest: URLRequest
    ) -> URLRequest {
        guard let originalRequest,
              let originalURL = originalRequest.url,
              let redirectedURL = proposedRequest.url,
              sameOrigin(originalURL, redirectedURL),
              let authorization = originalRequest.value(
                  forHTTPHeaderField: "Authorization"
              )
        else { return proposedRequest }

        var authenticatedRequest = proposedRequest
        authenticatedRequest.setValue(
            authorization,
            forHTTPHeaderField: "Authorization"
        )
        return authenticatedRequest
    }

    private nonisolated static func sameOrigin(_ lhs: URL, _ rhs: URL) -> Bool {
        lhs.scheme?.lowercased() == rhs.scheme?.lowercased()
            && lhs.host?.lowercased() == rhs.host?.lowercased()
            && effectivePort(for: lhs) == effectivePort(for: rhs)
    }

    private nonisolated static func effectivePort(for url: URL) -> Int? {
        if let port = url.port {
            return port
        }
        switch url.scheme?.lowercased() {
        case "http": return 80
        case "https": return 443
        default: return nil
        }
    }
}

private actor ProfileImageCache {
    enum RefreshResult: Sendable {
        case stored(URL)
        case missing
        case failed(String)
    }

    private nonisolated static var rootURL: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return caches.appending(path: "RemmichProfiles", directoryHint: .isDirectory)
    }

    nonisolated static func cachedURLIfPresent(namespace: String) -> URL? {
        let url = fileURL(namespace: namespace)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    /// session只负责头像请求，默认宿主沿用shared；测试可实例注入受限URLSession而不污染全局协议。
    func refresh(
        namespace: String,
        userID: String,
        endpoint: URL,
        accessToken: String,
        session: URLSession
    ) async -> RefreshResult {
        let url = endpoint
            .appending(path: "users")
            .appending(path: userID)
            .appending(path: "profile-image")
        var request = URLRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else {
                return .failed("The server returned an invalid response.")
            }
            if response.statusCode == 404 {
                remove(namespace: namespace)
                return .missing
            }
            guard (200 ..< 300).contains(response.statusCode), !data.isEmpty else {
                return .failed("The server returned status \(response.statusCode).")
            }
            let fileURL = Self.fileURL(namespace: namespace)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: fileURL, options: .atomic)
            return .stored(fileURL)
        } catch is CancellationError {
            return .failed("The request was cancelled.")
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    func remove(namespace: String) {
        try? FileManager.default.removeItem(at: Self.directoryURL(namespace: namespace))
    }

    private nonisolated static func directoryURL(namespace: String) -> URL {
        rootURL.appending(path: namespace, directoryHint: .isDirectory)
    }

    private nonisolated static func fileURL(namespace: String) -> URL {
        directoryURL(namespace: namespace).appending(path: "profile-image")
    }
}
