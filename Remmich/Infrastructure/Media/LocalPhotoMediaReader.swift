import AVFoundation
import Foundation
import Photos
import Synchronization
import UIKit

#if DEBUG
    /// 任务局部诊断只通知当前媒体读取者；不共享照片身份，不改变请求选项或正式版行为。
    nonisolated enum LocalPhotoRequestDiagnostics {
        @TaskLocal static var imageRequestStarted: (@MainActor @Sendable (_ isOriginal: Bool) -> Void)? = nil
    }
#endif

/// 本机current媒体展示边界；nil仅表示当前本机不可读，取消或调用方代际错误必须抛出，不能触发旧账户回源。
@MainActor protocol LocalPhotoMediaReading: Sendable {
    /// 仅由当前选中图片的详情页触发，可从iCloud取原图；不供网格预取或备份匹配使用。
    func original(for expected: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) async throws -> UIImage?
    /// 已确认Photos对象的当前身份；nil表示当前授权下对象不存在。
    func currentIdentity(for expected: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) throws -> LocalPhotoIdentity?
    func currentIdentityAsync(for expected: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) async throws -> LocalPhotoIdentity?
    /// 仅核对当前授权/源版本，不读取图片或联网；nil表示不能安全复用展示缓存。
    func thumbnailSourceVersion(for expected: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) throws -> String?
    /// Request factories may read only a previously prepared version; this method never fetches PHAsset.
    func cachedThumbnailSourceVersion(for expected: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) throws -> String?
    /// Actual loads prepare a fresh metadata observation off the main executor before consulting display caches.
    func prepareThumbnailSourceVersion(for expected: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) async throws -> String?
    /// expected来自已验证关联，targetPixels为当前界面请求像素；validateContext在读取前后验证账户/页面发布权。
    func image(for expected: LocalPhotoIdentity, targetPixels: MediaPixelSize,
               validateContext: @MainActor () throws -> Void) async throws -> UIImage?
    func thumbnail(for expected: LocalPhotoIdentity, targetPixels: MediaPixelSize,
                   validateContext: @MainActor () throws -> Void) async throws -> UIImage?
    /// 仅普通video身份可返回current播放项；LivePhoto motion不能伪装成独立video或原片备份证明。
    func playerItem(for expected: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) async throws -> AVPlayerItem?
}

extension LocalPhotoMediaReading {
    func currentIdentity(for expected: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) throws -> LocalPhotoIdentity? {
        try Task.checkCancellation(); try validateContext(); return expected
    }

    func currentIdentityAsync(for expected: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) async throws -> LocalPhotoIdentity? {
        try currentIdentity(for: expected, validateContext: validateContext)
    }

    func original(for _: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) async throws -> UIImage? {
        try Task.checkCancellation(); try validateContext()
        return nil
    }

    func thumbnailSourceVersion(for _: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) throws -> String? {
        try Task.checkCancellation(); try validateContext()
        return nil
    }

    func cachedThumbnailSourceVersion(for _: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) throws -> String? {
        try Task.checkCancellation(); try validateContext()
        return nil
    }

    func prepareThumbnailSourceVersion(for expected: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) async throws -> String? {
        try thumbnailSourceVersion(for: expected, validateContext: validateContext)
    }

    func thumbnail(for expected: LocalPhotoIdentity, targetPixels: MediaPixelSize,
                   validateContext: @MainActor () throws -> Void) async throws -> UIImage?
    {
        try await image(for: expected, targetPixels: targetPixels, validateContext: validateContext)
    }
}

/// 只比较当前可访问的公开Photos观察；补充编辑时间/尺寸，防止媒体请求期间的同对象变化被发布。
nonisolated struct LocalPhotoMediaObservation: Equatable, Sendable {
    /// 保留授权范围变化；full切换limited时即使对象仍存在，也重新走调用方关联判断。
    enum Access: Equatable, Sendable { case full, limited }
    let identity: LocalPhotoIdentity
    let access: Access
    let adjustmentTime: Date?
    let hasAdjustments: Bool
    let pixelWidth: Int
    let pixelHeight: Int
    let duration: TimeInterval
    let mediaSubtypes: UInt
}

/// PhotoKit异步回调的窄值边界；degraded只能占位，failed/cancelled不得被提升为成功本机图像。
nonisolated struct LocalPhotoImageDelivery: Sendable {
    let image: UIImage?
    let degraded: Bool
    let failed: Bool
}

/// 实际PhotoKit请求身份及线程安全取消动作；不包含URL、原片导出或任何下载许可。
nonisolated struct LocalPhotoMediaRequest: Sendable {
    let identifier: PHImageRequestID
    let cancel: @Sendable () -> Void
}

/// 隔离系统读取点以测试真实reader时序；默认实现只使用公开PhotoKit，options由reader构造，仅展示可从iCloud取图。
@MainActor protocol LocalPhotoMediaRequesting: Sendable {
    /// localIdentifier是当前设备Photos身份；返回当前公开观察，权限不足或对象消失返回nil。
    func observation(for localIdentifier: String) -> LocalPhotoMediaObservation?
    func cachedObservation(for localIdentifier: String) -> LocalPhotoMediaObservation?
    func prepareObservation(for localIdentifier: String) async throws -> LocalPhotoMediaObservation?
    /// expected限定当前源版本，targetPixels为界面像素，options由展示策略允许iCloud；任意线程多次result由上层gate收束，nil表示未启动。
    func requestImage(for expected: LocalPhotoIdentity, targetPixels: MediaPixelSize, options: PHImageRequestOptions,
                      result: @escaping @Sendable (LocalPhotoImageDelivery) -> Void) -> LocalPhotoMediaRequest?
    /// The caller has just prepared the current observation asynchronously; production must not fetch PHAsset here.
    func requestPreparedImage(for expected: LocalPhotoIdentity, targetPixels: MediaPixelSize, options: PHImageRequestOptions,
                              result: @escaping @Sendable (LocalPhotoImageDelivery) -> Void) -> LocalPhotoMediaRequest?
    func requestThumbnailImage(for expected: LocalPhotoIdentity, targetPixels: MediaPixelSize, options: PHImageRequestOptions,
                               result: @escaping @Sendable (LocalPhotoImageDelivery) -> Void) -> LocalPhotoMediaRequest?
    /// expected仅普通video，options限定current/Photos；result可在任意线程迟到，nil句柄表示未启动系统请求。
    func requestPlayerItem(for expected: LocalPhotoIdentity, options: PHVideoRequestOptions,
                           result: @escaping @Sendable (AVPlayerItem?) -> Void) -> LocalPhotoMediaRequest?
    /// Reuse the asynchronously prepared current asset; production must never fetch PHAsset here.
    func requestPreparedPlayerItem(for expected: LocalPhotoIdentity, options: PHVideoRequestOptions,
                                   result: @escaping @Sendable (AVPlayerItem?) -> Void) -> LocalPhotoMediaRequest?
}

extension LocalPhotoMediaRequesting {
    func requestPreparedPlayerItem(for expected: LocalPhotoIdentity, options: PHVideoRequestOptions,
                                   result: @escaping @Sendable (AVPlayerItem?) -> Void) -> LocalPhotoMediaRequest?
    {
        requestPlayerItem(for: expected, options: options, result: result)
    }

    func cachedObservation(for _: String) -> LocalPhotoMediaObservation? {
        nil
    }

    func prepareObservation(for localIdentifier: String) async throws -> LocalPhotoMediaObservation? {
        try Task.checkCancellation()
        return observation(for: localIdentifier)
    }

    func requestPreparedImage(for expected: LocalPhotoIdentity, targetPixels: MediaPixelSize, options: PHImageRequestOptions,
                              result: @escaping @Sendable (LocalPhotoImageDelivery) -> Void) -> LocalPhotoMediaRequest?
    {
        requestImage(for: expected, targetPixels: targetPixels, options: options, result: result)
    }

    func requestThumbnailImage(for expected: LocalPhotoIdentity, targetPixels: MediaPixelSize, options: PHImageRequestOptions,
                               result: @escaping @Sendable (LocalPhotoImageDelivery) -> Void) -> LocalPhotoMediaRequest?
    {
        requestImage(for: expected, targetPixels: targetPixels, options: options, result: result)
    }
}

/// current本机图片/视频读取编排；复用已有PhotoResourceRead的RequestID安装/取消/一次完成机制，不改变Saved Photos语义。
@MainActor struct PhotoKitLocalPhotoMediaReader: LocalPhotoMediaReading {
    private let driver: any LocalPhotoMediaRequesting
    private let timeout: Duration

    /// driver默认真实PhotoKit，timeout限制Photos/iCloud展示等待；nil不代表允许转向Immich。
    init(driver: any LocalPhotoMediaRequesting = PhotoKitLocalPhotoMediaDriver(), timeout: Duration = .seconds(20)) {
        self.driver = driver
        self.timeout = max(.milliseconds(1), timeout)
    }

    /// 目标像素沿用调用方界面规格；不请求original数据，不将degraded回调或失效源版本作为最终图像。
    func image(for expected: LocalPhotoIdentity, targetPixels: MediaPixelSize,
               validateContext: @MainActor () throws -> Void) async throws -> UIImage?
    {
        try await readImage(for: expected, targetPixels: targetPixels, acceptsDegraded: false, validateContext: validateContext)
    }

    func thumbnail(for expected: LocalPhotoIdentity, targetPixels: MediaPixelSize,
                   validateContext: @MainActor () throws -> Void) async throws -> UIImage?
    {
        try await readImage(for: expected, targetPixels: targetPixels, acceptsDegraded: true, validateContext: validateContext)
    }

    func original(for expected: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) async throws -> UIImage? {
        try await readImage(for: expected, targetPixels: .init(width: 4096, height: 4096), acceptsDegraded: false,
                            original: true, validateContext: validateContext)
    }

    func currentIdentity(for expected: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) throws -> LocalPhotoIdentity? {
        try checkContext(validateContext)
        let identity = currentObservation(expected)?.identity
        try checkContext(validateContext)
        return identity
    }

    func currentIdentityAsync(for expected: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) async throws -> LocalPhotoIdentity? {
        try checkContext(validateContext)
        let value = try await freshObservation(expected)
        try checkContext(validateContext)
        return value?.identity
    }

    func thumbnailSourceVersion(for expected: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) throws -> String? {
        try checkContext(validateContext)
        let value = currentObservation(expected)
        try checkContext(validateContext)
        return Self.version(value)
    }

    func cachedThumbnailSourceVersion(for expected: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) throws -> String? {
        try checkContext(validateContext)
        let value = usableObservation(driver.cachedObservation(for: expected.localIdentifier), expected: expected)
        try checkContext(validateContext)
        return Self.version(value)
    }

    func prepareThumbnailSourceVersion(for expected: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) async throws -> String? {
        try checkContext(validateContext)
        guard !expected.localIdentifier.isEmpty, expected.modificationDate != nil else { return nil }
        let observation = try await driver.prepareObservation(for: expected.localIdentifier)
        try checkContext(validateContext)
        return Self.version(usableObservation(observation, expected: expected))
    }

    private static func version(_ value: LocalPhotoMediaObservation?) -> String? {
        guard let value, let modified = value.identity.modificationDate else { return nil }
        return "\(value.identity.localIdentifier)|\(modified.timeIntervalSinceReferenceDate)|\(value.adjustmentTime?.timeIntervalSinceReferenceDate ?? -1)|\(value.hasAdjustments)|\(value.pixelWidth)x\(value.pixelHeight)|\(value.duration)|\(value.mediaSubtypes)|\(value.access)"
    }

    private func readImage(for expected: LocalPhotoIdentity, targetPixels: MediaPixelSize, acceptsDegraded: Bool, original: Bool = false,
                           validateContext: @MainActor () throws -> Void) async throws -> UIImage?
    {
        try checkContext(validateContext)
        guard targetPixels.width > 0, targetPixels.height > 0 else { return nil }
        let observation = try await freshObservation(expected)
        try checkContext(validateContext)
        guard let before = observation else { return nil }
        let read = PhotoResourceRead<UIImage>()
        let timer = deadline(read)
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try checkContext(validateContext)
            // gate先安装continuation，再接收可能同步到达的结果；ID返回之前的取消由install补发。
            let value: UIImage? = await withCheckedContinuation { continuation in
                read.begin(continuation)
                guard !Task.isCancelled else { read.cancel(); return }
                let options = PHImageRequestOptions()
                options.version = original ? .original : .current
                options.deliveryMode = acceptsDegraded ? .opportunistic : .highQualityFormat
                options.resizeMode = .fast
                options.isNetworkAccessAllowed = true
                let receive: @Sendable (LocalPhotoImageDelivery) -> Void = { delivery in
                    if delivery.failed {
                        read.finish(nil)
                    } else if !delivery.degraded || (acceptsDegraded && delivery.image != nil) {
                        read.finish(delivery.image)
                    }
                }
                let request = acceptsDegraded
                    ? driver.requestThumbnailImage(for: before.identity, targetPixels: targetPixels, options: options, result: receive)
                    : driver.requestPreparedImage(for: before.identity, targetPixels: targetPixels, options: options, result: receive)
                if let request {
                    read.install(request.cancel)
                } else {
                    read.finish(nil)
                }
            }
            try checkContext(validateContext)
            // 成功或miss都重新观察源；账户失效必须抛错，不能变成nil触发旧账户远端回源。
            let after = try await freshObservation(expected)
            try checkContext(validateContext)
            guard after == before else { return nil }
            return value
        } onCancel: { read.cancel() }
    }

    /// 视频current表示可包含Photos组合/编辑，直接返回AVPlayerItem；非video/未知版本/本机不可用只返回nil。
    func playerItem(for expected: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) async throws -> AVPlayerItem? {
        try checkContext(validateContext)
        guard expected.mediaKind == .video else { return nil }
        let observation = try await freshObservation(expected)
        try checkContext(validateContext)
        guard let before = observation else { return nil }
        let read = PhotoResourceRead<AVPlayerItem>()
        let timer = deadline(read, duration: .seconds(20))
        defer { timer.cancel() }
        return try await withTaskCancellationHandler {
            try checkContext(validateContext)
            // 与图片共用已存在的线程安全gate，避免迟到视频回调重复恢复或漏取消真实请求。
            let value: AVPlayerItem? = await withCheckedContinuation { continuation in
                read.begin(continuation)
                guard !Task.isCancelled else { read.cancel(); return }
                let options = PHVideoRequestOptions()
                options.version = .current
                options.isNetworkAccessAllowed = true
                let request = driver.requestPreparedPlayerItem(for: before.identity, options: options) { read.finish($0) }
                if let request {
                    read.install(request.cancel)
                } else {
                    read.finish(nil)
                }
            }
            try checkContext(validateContext)
            let after = try await freshObservation(expected)
            try checkContext(validateContext)
            guard after == before else { return nil }
            return value
        } onCancel: { read.cancel() }
    }

    /// 已确认的Photos对象以当前编辑版本为准；稳定本机ID及图片/视频大类必须一致。
    private func currentObservation(_ expected: LocalPhotoIdentity) -> LocalPhotoMediaObservation? {
        guard !expected.localIdentifier.isEmpty, expected.modificationDate != nil else { return nil }
        return usableObservation(driver.observation(for: expected.localIdentifier), expected: expected)
    }

    private func freshObservation(_ expected: LocalPhotoIdentity) async throws -> LocalPhotoMediaObservation? {
        guard !expected.localIdentifier.isEmpty, expected.modificationDate != nil else { return nil }
        let observation = try await driver.prepareObservation(for: expected.localIdentifier)
        return usableObservation(observation, expected: expected)
    }

    private func usableObservation(_ observed: LocalPhotoMediaObservation?, expected: LocalPhotoIdentity) -> LocalPhotoMediaObservation? {
        guard !expected.localIdentifier.isEmpty, expected.modificationDate != nil,
              let observed,
              observed.identity.localIdentifier == expected.localIdentifier,
              (observed.identity.mediaKind == .video) == (expected.mediaKind == .video) else { return nil }
        return observed
    }

    /// read为单个实际请求gate；系统无最终回调时有界取消，取消计时Task不影响已返回的媒体对象。
    private func deadline(_ read: PhotoResourceRead<some Sendable>, duration: Duration? = nil) -> Task<Void, Never> {
        let duration = duration ?? timeout
        return Task {
            do { try await Task.sleep(for: duration) }
            catch { return }
            guard !Task.isCancelled else { return }
            read.cancel()
        }
    }

    /// validate仅检查调用方发布代际；Task取消另行抛出，不能把用户退出误当本机miss再开始远端请求。
    private func checkContext(_ validate: @MainActor () throws -> Void) throws {
        try Task.checkCancellation()
        try validate()
    }
}

/// Only bounded public metadata and their PhotoKit request snapshots are cached. A callback invalidates the epoch
/// synchronously on its own queue, so a queued MainActor notification cannot expose an old key.
@MainActor final class LocalPhotoMediaObservationCache: NSObject, PHPhotoLibraryChangeObserver {
    private struct Entry { let value: LocalPhotoMediaObservation; let asset: PHAsset?; var used: UInt64 }
    private nonisolated let invalidationEpoch = Mutex(UUID())
    private let capacity: Int
    private let observeChanges: Bool
    private var activeEpoch = UUID()
    private var currentAccess: LocalPhotoMediaObservation.Access?
    private var entries: [String: Entry] = [:]
    private var clock: UInt64 = 0

    init(capacity: Int = 512, observeChanges: Bool = true) {
        self.capacity = max(1, capacity); self.observeChanges = observeChanges
        super.init()
        if observeChanges {
            PHPhotoLibrary.shared().register(self)
        }
    }

    deinit {
        if observeChanges {
            PHPhotoLibrary.shared().unregisterChangeObserver(self)
        }
    }

    nonisolated func photoLibraryDidChange(_: PHChange) {
        invalidate()
    }

    nonisolated func invalidate() {
        invalidationEpoch.withLock { $0 = UUID() }
    }

    func epoch(access: LocalPhotoMediaObservation.Access?) -> UUID {
        let stamp = invalidationEpoch.withLock { $0 }
        if stamp != activeEpoch || access != currentAccess {
            entries.removeAll(keepingCapacity: true)
            activeEpoch = stamp; currentAccess = access
        }
        return stamp
    }

    func cached(for id: String, access: LocalPhotoMediaObservation.Access?) -> LocalPhotoMediaObservation? {
        let stamp = epoch(access: access)
        guard access != nil, var entry = entries[id] else { return nil }
        clock &+= 1; entry.used = clock; entries[id] = entry
        guard invalidationEpoch.withLock({ $0 }) == stamp else { return nil }
        return entry.value
    }

    func preparedAsset(for expected: LocalPhotoIdentity, access: LocalPhotoMediaObservation.Access?) -> PHAsset? {
        let stamp = epoch(access: access)
        guard access != nil, let entry = entries[expected.localIdentifier], entry.value.identity == expected,
              invalidationEpoch.withLock({ $0 }) == stamp else { return nil }
        return entry.asset
    }

    @discardableResult func store(_ value: LocalPhotoMediaObservation?, for id: String,
                                  access: LocalPhotoMediaObservation.Access?, epoch expectedEpoch: UUID, asset: PHAsset? = nil) -> Bool
    {
        guard epoch(access: access) == expectedEpoch, let access else { return false }
        guard let value else { entries.removeValue(forKey: id); return true }
        guard value.identity.localIdentifier == id, value.access == access else {
            entries.removeValue(forKey: id); return false
        }
        clock &+= 1; entries[id] = .init(value: value, asset: asset, used: clock)
        if entries.count > capacity, let oldest = entries.min(by: { $0.value.used < $1.value.used })?.key {
            entries.removeValue(forKey: oldest)
        }
        return true
    }
}

/// PHAsset is SDK-declared NS_SWIFT_SENDABLE. Only the bounded prepared request snapshot is
/// retained, never a full-library fetch result, PHAssetResource array or original media bytes.
nonisolated struct LocalPhotoPreparedMediaObservation: Sendable {
    let observation: LocalPhotoMediaObservation
    let asset: PHAsset?
}

/// One render wave becomes one bounded metadata fetch; identical ID/epoch requests share it.
@MainActor final class LocalPhotoObservationBatcher {
    typealias Loader = @Sendable ([String]) async throws -> [LocalPhotoPreparedMediaObservation]
    private nonisolated struct Key: Hashable, Sendable { let id: String; let epoch: UUID }
    private let loader: Loader
    private let coalesce: @MainActor @Sendable () async -> Void
    private var pending: [Key] = []
    private var inFlight: Set<Key> = []
    private var waiters: [Key: [UUID: CheckedContinuation<LocalPhotoPreparedMediaObservation?, any Error>]] = [:]
    private var task: Task<Void, Never>?

    init(loader: @escaping Loader, coalesce: @escaping @MainActor @Sendable () async -> Void = { await Task.yield() }) {
        self.loader = loader; self.coalesce = coalesce
    }

    /// Anonymous queue depth also lets synthetic tests hold one render wave deterministically.
    var pendingIdentityCount: Int {
        pending.count
    }

    var waitingRequestCount: Int {
        waiters.values.reduce(0) { $0 + $1.count }
    }

    func observation(for id: String, epoch: UUID) async throws -> LocalPhotoPreparedMediaObservation? {
        try Task.checkCancellation()
        let key = Key(id: id, epoch: epoch), token = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                guard waiters[key] != nil || inFlight.contains(key) || Set(waiters.keys).union(inFlight).count < 512 else {
                    continuation.resume(throwing: LocalMediaMetadataError.invalidBatch); return
                }
                if waiters[key] == nil, !inFlight.contains(key) {
                    pending.append(key)
                }
                waiters[key, default: [:]][token] = continuation
                if task == nil {
                    task = Task { await coalesce(); await drain() }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel(key, token: token) }
        }
    }

    private func cancel(_ key: Key, token: UUID) {
        guard let waiter = waiters[key]?.removeValue(forKey: token) else { return }
        if waiters[key]?.isEmpty == true {
            waiters.removeValue(forKey: key); pending.removeAll { $0 == key }
        }
        waiter.resume(throwing: CancellationError())
    }

    private func drain() async {
        defer { task = nil }
        while !pending.isEmpty {
            let keys = Array(pending.prefix(64)); pending.removeFirst(keys.count)
            inFlight.formUnion(keys)
            var seen = Set<String>()
            let ids = keys.map(\.id).filter { seen.insert($0).inserted }
            do {
                let values = try await loader(ids)
                guard values.count <= ids.count, Set(values.map(\.observation.identity.localIdentifier)).count == values.count,
                      values.allSatisfy({ seen.contains($0.observation.identity.localIdentifier) }) else { throw LocalMediaMetadataError.invalidBatch }
                let byID = Dictionary(uniqueKeysWithValues: values.map { ($0.observation.identity.localIdentifier, $0) })
                for key in keys {
                    inFlight.remove(key)
                    let observers = waiters.removeValue(forKey: key) ?? [:]
                    for observer in observers.values {
                        observer.resume(returning: byID[key.id])
                    }
                }
            } catch {
                for key in keys {
                    inFlight.remove(key)
                    let observers = waiters.removeValue(forKey: key) ?? [:]
                    for observer in observers.values {
                        observer.resume(throwing: error)
                    }
                }
            }
        }
    }
}

/// 真实公开PhotoKit请求适配；读取当前授权对象，禁止资源导出、私有KVC或把LivePhoto当普通视频。
@MainActor struct PhotoKitLocalPhotoMediaDriver: LocalPhotoMediaRequesting {
    private let observationCache: LocalPhotoMediaObservationCache
    private let authorization: @MainActor () -> LocalPhotoMediaObservation.Access?
    private let observationBatcher: LocalPhotoObservationBatcher

    init(observationCache: LocalPhotoMediaObservationCache? = nil,
         authorization: @escaping @MainActor () -> LocalPhotoMediaObservation.Access? = { PhotoKitLocalPhotoMediaDriver.photosAccess() },
         observationLoader: (@Sendable (String) async throws -> LocalPhotoMediaObservation?)? = nil,
         batchObservationLoader: LocalPhotoObservationBatcher.Loader? = nil)
    {
        self.observationCache = observationCache ?? .init()
        self.authorization = authorization
        let loader: LocalPhotoObservationBatcher.Loader = if let batchObservationLoader {
            batchObservationLoader
        } else if let observationLoader {
            { ids in
                var values: [LocalPhotoPreparedMediaObservation] = []
                for id in ids {
                    if let value = try await observationLoader(id) {
                        values.append(.init(observation: value, asset: nil))
                    }
                }
                return values
            }
        } else {
            { try await PhotoKitLocalPhotoMediaDriver.fetchObservations($0) }
        }
        observationBatcher = .init(loader: loader)
    }

    func cachedObservation(for localIdentifier: String) -> LocalPhotoMediaObservation? {
        observationCache.cached(for: localIdentifier, access: access())
    }

    func prepareObservation(for localIdentifier: String) async throws -> LocalPhotoMediaObservation? {
        try Task.checkCancellation()
        let before = access(), stamp = observationCache.epoch(access: before)
        guard before != nil, !localIdentifier.isEmpty else { return nil }
        let prepared = try await observationBatcher.observation(for: localIdentifier, epoch: stamp)
        let value = prepared?.observation
        try Task.checkCancellation()
        let after = access()
        guard before == after, observationCache.store(value, for: localIdentifier, access: after, epoch: stamp, asset: prepared?.asset),
              observationCache.epoch(access: after) == stamp
        else {
            _ = observationCache.epoch(access: after)
            return nil
        }
        return value
    }

    /// The entire wave is queried once off MainActor. SDK-Sendable asset snapshots remain bounded.
    @concurrent private static func fetchObservations(_ ids: [String]) async throws -> [LocalPhotoPreparedMediaObservation] {
        try Task.checkCancellation()
        guard ids.count <= 64, Set(ids).count == ids.count else { throw LocalMediaMetadataError.invalidBatch }
        guard let before = photosAccess() else { return [] }
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: LocalPhotoExplicitAssetQuery.options())
        var values: [LocalPhotoPreparedMediaObservation] = []
        for index in 0 ..< assets.count {
            try Task.checkCancellation()
            let asset = assets.object(at: index)
            guard let identity = photosIdentity(asset) else { continue }
            let value = LocalPhotoMediaObservation(identity: identity, access: before, adjustmentTime: asset.adjustmentTimestamp,
                                                   hasAdjustments: asset.hasAdjustments, pixelWidth: asset.pixelWidth,
                                                   pixelHeight: asset.pixelHeight, duration: asset.duration, mediaSubtypes: asset.mediaSubtypes.rawValue)
            values.append(.init(observation: value, asset: asset))
        }
        try Task.checkCancellation()
        guard photosAccess() == before else { return [] }
        return values
    }

    /// Thumbnail before-observation already prepared this exact current asset off MainActor.
    /// An intervening change/permission epoch is a miss, never a synchronous fetch fallback.
    func requestThumbnailImage(for expected: LocalPhotoIdentity, targetPixels: MediaPixelSize, options: PHImageRequestOptions,
                               result: @escaping @Sendable (LocalPhotoImageDelivery) -> Void) -> LocalPhotoMediaRequest?
    {
        guard options.version == .current, let asset = observationCache.preparedAsset(for: expected, access: access()) else { return nil }
        return requestImage(asset: asset, targetPixels: targetPixels, options: options, contentMode: .aspectFill, result: result)
    }

    /// Detail previews and originals reuse the exact asynchronously prepared asset. An invalidated
    /// access/source epoch is a miss; never perform a synchronous PhotoKit fetch on this path.
    func requestPreparedImage(for expected: LocalPhotoIdentity, targetPixels: MediaPixelSize, options: PHImageRequestOptions,
                              result: @escaping @Sendable (LocalPhotoImageDelivery) -> Void) -> LocalPhotoMediaRequest?
    {
        guard options.version == .current || options.version == .original,
              let asset = observationCache.preparedAsset(for: expected, access: access()) else { return nil }
        return requestImage(asset: asset, targetPixels: targetPixels, options: options, contentMode: .aspectFit, result: result)
    }

    /// localIdentifier限定当前设备；权限不足/对象消失不弹框、不请求文件，返回nil供远端显示回退。
    func observation(for localIdentifier: String) -> LocalPhotoMediaObservation? {
        guard let access = access(), let asset = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: LocalPhotoExplicitAssetQuery.options()).firstObject,
              let identity = identity(asset), let after = self.access(), after == access else { return nil }
        return .init(identity: identity, access: access, adjustmentTime: asset.adjustmentTimestamp, hasAdjustments: asset.hasAdjustments,
                     pixelWidth: asset.pixelWidth, pixelHeight: asset.pixelHeight, duration: asset.duration, mediaSubtypes: asset.mediaSubtypes.rawValue)
    }

    /// options由真实展示reader固定current/original，可由Photos取iCloud；result只接收图片/质量状态，不发布原始PhotoKit错误正文。
    func requestImage(for expected: LocalPhotoIdentity, targetPixels: MediaPixelSize, options: PHImageRequestOptions,
                      result: @escaping @Sendable (LocalPhotoImageDelivery) -> Void) -> LocalPhotoMediaRequest?
    {
        guard let asset = asset(expected),
              options.version == .current || options.version == .original else { return nil }
        return requestImage(asset: asset, targetPixels: targetPixels, options: options, result: result)
    }

    private func requestImage(asset: PHAsset, targetPixels: MediaPixelSize, options: PHImageRequestOptions,
                              contentMode: PHImageContentMode = .aspectFit,
                              result: @escaping @Sendable (LocalPhotoImageDelivery) -> Void) -> LocalPhotoMediaRequest
    {
        let manager = PHImageManager.default()
        let size = options.version == .original ? PHImageManagerMaximumSize : CGSize(width: targetPixels.width, height: targetPixels.height)
        #if DEBUG
            LocalPhotoRequestDiagnostics.imageRequestStarted?(options.version == .original)
        #endif
        let id = manager.requestImage(for: asset, targetSize: size,
                                      contentMode: contentMode, options: options)
        { @Sendable image, info in
            let failed = (info?[PHImageCancelledKey] as? Bool == true) || info?[PHImageErrorKey] != nil
            result(.init(image: failed ? nil : image, degraded: info?[PHImageResultIsDegradedKey] as? Bool == true, failed: failed))
        }
        return .init(identifier: id, cancel: { manager.cancelImageRequest(id) })
    }

    /// 仅当前普通video生成播放项；Photos可能返回AVComposition，调用方不得强制转换为AVURLAsset。
    func requestPreparedPlayerItem(for expected: LocalPhotoIdentity, options: PHVideoRequestOptions,
                                   result: @escaping @Sendable (AVPlayerItem?) -> Void) -> LocalPhotoMediaRequest?
    {
        guard expected.mediaKind == .video,
              let asset = observationCache.preparedAsset(for: expected, access: access()),
              options.version == .current, options.isNetworkAccessAllowed else { return nil }
        return requestPlayerItem(asset: asset, options: options, result: result)
    }

    func requestPlayerItem(for expected: LocalPhotoIdentity, options: PHVideoRequestOptions,
                           result: @escaping @Sendable (AVPlayerItem?) -> Void) -> LocalPhotoMediaRequest?
    {
        guard expected.mediaKind == .video, let asset = asset(expected), options.version == .current, options.isNetworkAccessAllowed else { return nil }
        return requestPlayerItem(asset: asset, options: options, result: result)
    }

    private func requestPlayerItem(asset: PHAsset, options: PHVideoRequestOptions,
                                   result: @escaping @Sendable (AVPlayerItem?) -> Void) -> LocalPhotoMediaRequest
    {
        let manager = PHImageManager.default()
        let id = manager.requestPlayerItem(forVideo: asset, options: options) { @Sendable item, info in
            let failed = (info?[PHImageCancelledKey] as? Bool == true) || info?[PHImageErrorKey] != nil
            result(failed ? nil : item)
        }
        return .init(identifier: id, cancel: { manager.cancelImageRequest(id) })
    }

    /// expected是本次读取前的最新观察版本；系统调用前再次核对，不使用旧PHAsset实例。
    private func asset(_ expected: LocalPhotoIdentity) -> PHAsset? {
        guard access() != nil, let asset = PHAsset.fetchAssets(withLocalIdentifiers: [expected.localIdentifier], options: LocalPhotoExplicitAssetQuery.options()).firstObject,
              identity(asset) == expected, access() != nil else { return nil }
        return asset
    }

    /// asset是当前公开对象；非图片/视频不构造身份，LivePhoto明确保留独立kind以阻止错误视频入口。
    private func identity(_ asset: PHAsset) -> LocalPhotoIdentity? {
        Self.photosIdentity(asset)
    }

    private nonisolated static func photosIdentity(_ asset: PHAsset) -> LocalPhotoIdentity? {
        guard asset.mediaType == .image || asset.mediaType == .video else { return nil }
        let kind: LocalPhotoIdentity.MediaKind = asset.mediaType == .video ? .video : asset.mediaSubtypes.contains(.photoLive) ? .livePhoto : .image
        return .init(localIdentifier: asset.localIdentifier, modificationDate: asset.modificationDate, mediaKind: kind)
    }

    /// 只接受系统已有授权；不在图片/视频加载期间触发权限提示；联网仅由Photos展示请求管理。
    private func access() -> LocalPhotoMediaObservation.Access? {
        authorization()
    }

    private nonisolated static func photosAccess() -> LocalPhotoMediaObservation.Access? {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized: .full
        case .limited: .limited
        default: nil
        }
    }
}
