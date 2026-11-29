import AVFoundation
import Foundation
import Nuke
import Observation
import Synchronization
import Testing
import UIKit
@testable import Remmich

/// 真实恢复/匹配Controller→MediaLibraryController→Nuke链；仅替换Photos/远端metadata/字节来源，不复制路由算法。
@Suite("Local media Nuke routing", .serialized)
@MainActor struct LocalMediaNukeRoutingTests {
    @Test func originObservationTracksOnlyTheSelectedAssetRevisionAndActualChanges() async throws {
        let fixture = try await routingFixture()
        defer { fixture.close() }
        let changes = RoutingOriginChanges()
        withObservationTracking {
            #expect(fixture.media.mediaReadOrigin(assetID: fixture.assetID, revision: routingRevision) == nil)
        } onChange: { changes.record() }
        fixture.media.recordVideoMediaOrigin(.devicePhotos, assetID: "another-asset", revision: routingRevision)
        fixture.media.recordVideoMediaOrigin(.immichResource, assetID: fixture.assetID, revision: routingRevision.addingTimeInterval(1))
        #expect(changes.isEmpty)
        fixture.media.recordVideoMediaOrigin(.devicePhotos, assetID: fixture.assetID, revision: routingRevision)
        #expect(changes.count == 1)
        withObservationTracking {
            #expect(fixture.media.mediaReadOrigin(assetID: fixture.assetID, revision: routingRevision) == .devicePhotos)
        } onChange: { changes.record() }
        fixture.media.recordVideoMediaOrigin(.devicePhotos, assetID: fixture.assetID, revision: routingRevision)
        fixture.media.recordVideoMediaOrigin(.immichResource, assetID: "another-asset", revision: routingRevision)
        #expect(changes.count == 1)
        fixture.media.recordVideoMediaOrigin(.immichResource, assetID: fixture.assetID, revision: routingRevision)
        #expect(changes.count == 2)
    }

    @Test(arguments: [false, true])
    func retiringOriginsNotifiesTheViewerAndCannotSurviveAccountRestoration(changeAccount: Bool) async throws {
        let fixture = try await routingFixture()
        defer { fixture.close() }
        fixture.media.recordVideoMediaOrigin(.devicePhotos, assetID: fixture.assetID, revision: routingRevision)
        let changes = RoutingOriginChanges()
        withObservationTracking {
            #expect(fixture.media.mediaReadOrigin(assetID: fixture.assetID, revision: routingRevision) == .devicePhotos)
        } onChange: { changes.record() }
        if changeAccount {
            let next = routingSession(owner: UUID().uuidString, endpoint: fixture.session.apiURL)
            fixture.media.configure(session: next, activeEndpoint: next.apiURL)
        } else {
            fixture.media.clearAll()
        }
        #expect(!changes.isEmpty)
        #expect(fixture.media.mediaReadOrigin(assetID: fixture.assetID, revision: routingRevision) == nil)
        fixture.media.configure(session: fixture.session, activeEndpoint: fixture.session.apiURL)
        let restore = try #require(fixture.matches.restoreAndRefresh(using: fixture.media.management, scope: MediaAccountScope(session: fixture.session)))
        await restore.value
        try #require(fixture.matches.association(assetID: fixture.assetID, revision: routingRevision) != nil)
        #expect(fixture.media.mediaReadOrigin(assetID: fixture.assetID, revision: routingRevision) == nil)
        withObservationTracking {
            _ = fixture.media.mediaReadOrigin(assetID: fixture.assetID, revision: routingRevision)
        } onChange: { changes.record() }
        let before = changes.count
        fixture.media.recordVideoMediaOrigin(.devicePhotos, assetID: fixture.assetID, revision: routingRevision)
        #expect(changes.count == before + 1)
    }

    @Test(arguments: [false, true])
    func boundedOriginCacheRevokesItsEvictedObservedBox(hasOrigin: Bool) async throws {
        let fixture = try await routingFixture()
        defer { fixture.close() }
        if hasOrigin {
            fixture.media.recordVideoMediaOrigin(.devicePhotos, assetID: fixture.assetID, revision: routingRevision)
        }
        let changes = RoutingOriginChanges()
        withObservationTracking {
            _ = fixture.media.mediaReadOrigin(assetID: fixture.assetID, revision: routingRevision)
        } onChange: { changes.record() }
        for index in 0 ..< 255 {
            fixture.media.recordVideoMediaOrigin(.devicePhotos, assetID: "unrelated-\(index)", revision: routingRevision)
        }
        #expect(changes.isEmpty)
        fixture.media.recordVideoMediaOrigin(.devicePhotos, assetID: "capacity-overflow", revision: routingRevision)
        #expect(changes.count == 1)
        #expect(fixture.media.mediaReadOrigin(assetID: fixture.assetID, revision: routingRevision) == nil)
        withObservationTracking {
            _ = fixture.media.mediaReadOrigin(assetID: fixture.assetID, revision: routingRevision)
        } onChange: { changes.record() }
        fixture.media.recordVideoMediaOrigin(.devicePhotos, assetID: fixture.assetID, revision: routingRevision)
        #expect(changes.count == 2)
    }

    @Test(.timeLimit(.minutes(1))) func strictServerOnlyEvidenceActuallyLoadsImmichThumbnailThroughNuke() async throws {
        let fixture = try await routingFixture(strictPhotoSourcePolicy: true, hasAssociation: false)
        defer { fixture.close() }
        let request = try #require(fixture.media.imageRequest(for: fixture.descriptor(.thumbnail)))
        let pipeline = try #require(fixture.media.pipeline)
        let response = try await pipeline.imageTask(with: request).response
        #expect(response.image.size == CGSize(width: 11, height: 7))
        #expect(fixture.reader.imageReads == 0 && fixture.reader.originalReads == 0)
        let facts = try #require(fixture.sourceFacts)
        let saved = await facts.savedFacts
        #expect(saved.count == 1 && saved.first?.displayRevision == routingRevision)
        #expect(fixture.matches.permitsImmichFallback(assetID: fixture.assetID, revision: routingRevision))
        #expect(fixture.evidenceServer?.requests == ["asset", "metadata"])
        try routingAssertRemote(fixture.loader.requests, fixture: fixture, derivative: .thumbnail)
        // This viewer-facing API is intentionally limited to associated Photos assets.
        // The actual thumbnail source is verified above through the authenticated DataLoader.
        #expect(fixture.media.mediaReadOrigin(assetID: fixture.assetID, revision: routingRevision) == nil)
    }

    @Test(.timeLimit(.minutes(1)))
    func lateServerOnlyThumbnailCannotPublishAfterPositivePhotosIdentityAppears() async throws {
        let fixture = try await routingFixture(strictPhotoSourcePolicy: true, hasAssociation: false, holdRemote: true)
        defer { fixture.close() }
        let gate = try #require(fixture.remoteGate)
        let request = try #require(fixture.media.imageRequest(for: fixture.descriptor(.thumbnail)))
        let pipeline = try #require(fixture.media.pipeline)
        let imageTask = pipeline.imageTask(with: request)
        let pending = Task { try await imageTask.response }
        let watcher = Task { _ = await pending.result; gate.finished() }
        guard await gate.waitForEntry() else {
            await watcher.value
            Issue.record("Server-only request must reach the actual remote DataLoader before retirement.")
            return
        }
        #expect(fixture.matches.permitsImmichFallback(assetID: fixture.assetID, revision: routingRevision))
        let facts = try #require(fixture.sourceFacts)
        _ = try await facts.merge(fixture.association, scope: MediaAccountScope(session: fixture.session), access: .full, permit: LocalMediaSavePermit())
        fixture.matches.acceptBackupMatches([fixture.association], using: fixture.media.management)
        #expect(fixture.matches.association(assetID: fixture.assetID, revision: routingRevision) == fixture.association)
        #expect(!fixture.matches.permitsImmichFallback(assetID: fixture.assetID, revision: routingRevision))
        gate.release(); await gate.waitForReturn(); await watcher.value
        do {
            _ = try await pending.value
            Issue.record("A retired server-only request must not publish Immich pixels.")
        } catch {
            let failure = try #require(error as? ImagePipeline.Error)
            #expect(failure.dataLoadingError is LocalPhotoDisplayEvidencePending)
        }
        #expect(fixture.media.mediaReadOrigin(assetID: fixture.assetID, revision: routingRevision) == nil)
        #expect(fixture.reader.imageReads == 0 && fixture.reader.originalReads == 0)
        try routingAssertRemote(fixture.loader.requests, fixture: fixture, derivative: .thumbnail)
    }

    @Test func thumbnailRequestConstructionDoesNotSynchronouslyObservePhotos() async throws {
        let fixture = try await routingFixture()
        defer { fixture.close() }
        fixture.reader.thumbnailVersion = "already-prepared-version"
        for _ in 0 ..< 1000 {
            _ = try #require(fixture.media.imageRequest(for: fixture.descriptor(.thumbnail)))
        }
        #expect(fixture.reader.freshSourceVersionReads == 0 && fixture.reader.imageReads == 0)
        #expect(fixture.loader.requests.isEmpty)
    }

    @Test func validatedWarmThumbnailDoesNotFetchFreshPhotosMetadataAgain() async throws {
        let fixture = try await routingFixture()
        defer { fixture.close() }
        fixture.reader.thumbnailVersion = "stable-prepared-photos-version"
        let pipeline = try #require(fixture.media.pipeline)
        let first = try #require(fixture.media.imageRequest(for: fixture.descriptor(.thumbnail)))
        _ = try await pipeline.imageTask(with: first).response
        let freshReads = fixture.reader.freshSourceVersionReads
        #expect(fixture.reader.imageReads == 1)
        let second = try #require(fixture.media.imageRequest(for: fixture.descriptor(.thumbnail)))
        let cached = try await pipeline.imageTask(with: second).response
        #expect(cached.image.size == CGSize(width: 3, height: 2))
        #expect(fixture.reader.imageReads == 1 && fixture.reader.freshSourceVersionReads == freshReads)
        #expect(fixture.loader.requests.isEmpty)
    }

    @Test func speculativeKnownPhotosRequestsCannotOccupyVisibleCloudLoadingSlots() async throws {
        let fixture = try await routingFixture()
        defer { fixture.close() }
        let pipeline = try #require(fixture.media.pipeline)
        let speculative = try #require(fixture.media.imageRequest(for: fixture.descriptor(.thumbnail), priority: .low, isSpeculative: true))
        #expect(speculative.options.contains(.returnCacheDataDontLoad))
        do {
            _ = try await pipeline.imageTask(with: speculative).response
            Issue.record("A cold speculative Photos request must not start a cloud read.")
        } catch {
            guard case .dataMissingInCache = try #require(error as? ImagePipeline.Error) else {
                Issue.record("Expected a cache-only miss before the producer starts."); return
            }
        }
        #expect(fixture.reader.imageReads == 0 && fixture.loader.requests.isEmpty)
        let lowPriorityVisible = try #require(fixture.media.imageRequest(for: fixture.descriptor(.thumbnail), priority: .low))
        #expect(!lowPriorityVisible.options.contains(.returnCacheDataDontLoad))
        let visible = try #require(fixture.media.imageRequest(for: fixture.descriptor(.thumbnail), priority: .normal))
        #expect(!visible.options.contains(.returnCacheDataDontLoad))
        let result = try await pipeline.imageTask(with: visible).response
        #expect(result.image.size == CGSize(width: 3, height: 2))
        #expect(fixture.reader.imageReads == 1 && fixture.loader.requests.isEmpty)
    }

    /// 生产规则不能由预取优先级或useLocalPhotos参数绕过，也不能以Photos暂不可见推断server-only。
    @Test(arguments: [true, false])
    func strictThumbnailPolicyDoesNotFetchImmichAfterLocalMiss(_ hasAuthorizedIdentity: Bool) async throws {
        let fixture = try await routingFixture(localImage: false, photosObjectExists: false, strictPhotoSourcePolicy: true)
        defer { fixture.close() }
        if !hasAuthorizedIdentity {
            fixture.inventory.authorization = .denied
        }
        let request = try #require(fixture.media.imageRequest(for: fixture.descriptor(.thumbnail), priority: .normal,
                                                              useSavedPhotos: false, useLocalPhotos: false))
        let pipeline = try #require(fixture.media.pipeline)
        do {
            _ = try await pipeline.imageTask(with: request).response
            Issue.record("Unconfirmed Photos source must remain pending.")
        } catch {
            let failure = try #require(error as? ImagePipeline.Error)
            #expect(failure.dataLoadingError is LocalPhotoDisplayEvidencePending)
        }
        #expect(fixture.loader.requests.isEmpty)
        #expect(fixture.reader.originalReads == 0)
        #expect(fixture.reader.imageReads == (hasAuthorizedIdentity ? 1 : 0))
    }

    /// 已确认存在的Photos对象只由Photos/iCloud提供原图；暂不可读不能切成Immich字节。
    @Test(arguments: [true, false])
    func viewerOriginalUsesExistingPhotosAsOnlySource(_ localOriginal: Bool) async throws {
        let fixture = try await routingFixture()
        defer { fixture.close() }
        fixture.reader.returnsOriginal = localOriginal
        let asset = TimelineAssetSummary(id: fixture.assetID, ownerID: fixture.session.userID, capturedAt: routingRevision,
                                         uploadedAt: routingRevision, localOffsetHours: 0, mediaKind: .image,
                                         durationMilliseconds: nil, aspectRatio: 1.5, isFavorite: false, visibility: .timeline,
                                         livePhotoVideoID: nil, stack: nil, projectionType: nil, thumbhash: nil,
                                         thumbnailRevision: routingRevision)
        let request = try #require(fixture.media.viewerOriginalRequest(for: asset))
        let pipeline = try #require(fixture.media.pipeline)
        if localOriginal {
            let result = try await pipeline.imageTask(with: request).response
            #expect(result.image.size == CGSize(width: 3, height: 2))
        } else {
            await routingExpectUnavailable(request, pipeline: pipeline)
        }
        #expect(fixture.reader.originalReads == 1 && fixture.reader.imageReads == 0)
        #expect(fixture.loader.requests.isEmpty)
    }

    /// 原图读取只有在当前授权下Photos对象确实缺失时，才能交给既有鉴权Immich原图通道。
    @Test func viewerOriginalFallsBackOnlyWhenPhotosObjectIsAbsent() async throws {
        let fixture = try await routingFixture(localImage: false, photosObjectExists: false)
        defer { fixture.close() }
        let asset = TimelineAssetSummary(id: fixture.assetID, ownerID: fixture.session.userID, capturedAt: routingRevision,
                                         uploadedAt: routingRevision, localOffsetHours: 0, mediaKind: .image,
                                         durationMilliseconds: nil, aspectRatio: 1.5, isFavorite: false, visibility: .timeline,
                                         livePhotoVideoID: nil, stack: nil, projectionType: nil, thumbhash: nil,
                                         thumbnailRevision: routingRevision)
        let request = try #require(fixture.media.viewerOriginalRequest(for: asset))
        let pipeline = try #require(fixture.media.pipeline)
        let result = try await pipeline.imageTask(with: request).response
        #expect(result.image.size == CGSize(width: 11, height: 7))
        #expect(fixture.reader.originalReads == 1 && fixture.reader.imageReads == 0)
        try routingAssertRemote(fixture.loader.requests, fixture: fixture, original: true)
    }

    /// 丢弃内存后仍从展示磁盘缓存读；Photos源版本变化后必须重新读取。
    @Test func localThumbnailSurvivesMemoryEvictionAndInvalidatesWithSource() async throws {
        let fixture = try await routingFixture()
        defer { fixture.close() }
        fixture.reader.thumbnailVersion = "current-v1"
        let pipeline = try #require(fixture.media.pipeline)
        let request = try #require(fixture.media.imageRequest(for: fixture.descriptor(.thumbnail)))
        _ = try await pipeline.imageTask(with: request).response
        pipeline.cache.removeAll(caches: [.memory])
        _ = try await pipeline.imageTask(with: request).response
        #expect(fixture.reader.imageReads == 1 && fixture.loader.requests.isEmpty)
        fixture.reader.thumbnailVersion = "current-v2"
        let updated = try #require(fixture.media.imageRequest(for: fixture.descriptor(.thumbnail)))
        #expect(updated.imageID != request.imageID)
        _ = try await pipeline.imageTask(with: updated).response
        #expect(fixture.reader.imageReads == 2 && fixture.loader.requests.isEmpty)
    }

    /// 超过Nuke槽位的请求都必须结束：对象存在但不可读全部明确失败；对象缺失才可完成鉴权回源。
    @Test(.timeLimit(.minutes(1)), arguments: [true, false])
    func concurrentLocalMissesCannotDeadlockRemoteFallback(_ photosObjectExists: Bool) async throws {
        let fixture = try await routingFixture(localImage: false, photosObjectExists: photosObjectExists)
        defer { fixture.close() }
        let pipeline = try #require(fixture.media.pipeline)
        var requests: [ImageRequest] = []
        for side in 100 ..< 108 {
            let descriptor = MediaRequestDescriptor(assetID: fixture.assetID, updatedAt: routingRevision,
                                                    derivative: .thumbnail, targetPixels: .init(width: side, height: side))
            try requests.append(#require(fixture.media.imageRequest(for: descriptor)))
        }
        let count = try await withThrowingTaskGroup(of: Int.self) { group in
            for request in requests {
                group.addTask {
                    if photosObjectExists {
                        await routingExpectUnavailable(request, pipeline: pipeline)
                    } else {
                        let response = try await pipeline.imageTask(with: request).response
                        #expect(response.image.size == CGSize(width: 11, height: 7))
                    }
                    return 1
                }
            }
            var count = 0
            for try await completed in group {
                count += completed
            }
            return count
        }
        #expect(count == 8)
        #expect(fixture.loader.requests.isEmpty == photosObjectExists)
    }

    /// 三种展示规格都优先当前本机图；已存在的普通远端内存图不能让请求跳过本机关联。
    @Test(arguments: [MediaDerivative.thumbnail, .preview, .fullSize])
    func confirmedLocalImageAvoidsEveryRemoteDataLoad(_ derivative: MediaDerivative) async throws {
        let fixture = try await routingFixture()
        defer { fixture.close() }
        let descriptor = fixture.descriptor(derivative)
        let pipeline = try #require(fixture.media.pipeline)
        let remote = try #require(fixture.media.imageRequest(for: descriptor, useSavedPhotos: false, useLocalPhotos: false))
        pipeline.cache[remote] = ImageContainer(image: fixture.reader.remoteSizedImage)
        let request = try #require(fixture.media.imageRequest(for: descriptor))
        let result = try await pipeline.imageTask(with: request).response
        #expect(result.image.size == CGSize(width: 3, height: 2))
        #expect(request.url == nil && fixture.loader.requests.isEmpty && fixture.reader.imageReads == 1)
        #expect(fixture.media.mediaReadOrigin(assetID: fixture.assetID, revision: routingRevision) == .devicePhotos)
        let limit = derivative == .thumbnail ? 1024 : derivative == .preview ? 2048 : 4096
        #expect(fixture.reader.lastPixels == MediaPixelSize(width: limit, height: min(limit, 3000)))
    }

    /// Photos对象存在而展示读取暂不可用时，三种规格均不能悄悄回源或发布远端缓存。
    @Test(arguments: [MediaDerivative.thumbnail, .preview, .fullSize])
    func existingPhotosObjectWithUnavailablePixelsNeverFallsBack(_ derivative: MediaDerivative) async throws {
        let fixture = try await routingFixture(localImage: false)
        defer { fixture.close() }
        let request = try #require(fixture.media.imageRequest(for: fixture.descriptor(derivative)))
        let pipeline = try #require(fixture.media.pipeline)
        await routingExpectUnavailable(request, pipeline: pipeline)
        #expect(fixture.reader.imageReads == 1 && fixture.loader.requests.isEmpty)
        #expect(fixture.media.mediaReadOrigin(assetID: fixture.assetID, revision: routingRevision) == nil)
    }

    /// 当前Photos对象确实缺失才进入edited展示GET；完整请求/鉴权/结果尺寸仍须可观测。
    @Test func localMissUsesAuthenticatedRemotePipeline() async throws {
        let fixture = try await routingFixture(localImage: false, photosObjectExists: false)
        defer { fixture.close() }
        let request = try #require(fixture.media.imageRequest(for: fixture.descriptor()))
        let pipeline = try #require(fixture.media.pipeline)
        let result = try await pipeline.imageTask(with: request).response
        #expect(result.image.size == CGSize(width: 11, height: 7))
        #expect(fixture.reader.imageReads == 1 && fixture.loader.requests.count == 1)
        try routingAssertRemote(fixture.loader.requests, fixture: fixture)
        #expect(fixture.media.mediaReadOrigin(assetID: fixture.assetID, revision: routingRevision) == .immichResource)
    }

    /// wrapper每次仍验证本机，正常远端fallback可以复用已有缓存，不因修复旧local缓存绕过而重复加载远端。
    @Test func repeatedLocalMissKeepsNormalRemoteCache() async throws {
        let fixture = try await routingFixture(localImage: false, photosObjectExists: false)
        defer { fixture.close() }
        let request = try #require(fixture.media.imageRequest(for: fixture.descriptor()))
        let pipeline = try #require(fixture.media.pipeline)
        _ = try await pipeline.imageTask(with: request).response
        _ = try await pipeline.imageTask(with: request).response
        #expect(fixture.reader.imageReads == 2 && fixture.loader.requests.count == 1)
    }

    /// 请求已在Photos挂起才取消/换号/换端点；迟到nil不能触发任何旧账号远端回源。
    @Test(arguments: ["cancel", "account", "route"])
    func retiredInFlightLocalReadCannotStartOldFallback(_ mode: String) async throws {
        let fixture = try await routingFixture(localImage: false)
        defer { fixture.close() }
        fixture.reader.holdImage = true
        let request = try #require(fixture.media.imageRequest(for: fixture.descriptor()))
        let pipeline = try #require(fixture.media.pipeline)
        let pending = Task { try await pipeline.imageTask(with: request).response }
        let watcher = Task { _ = await pending.result; fixture.reader.gate.finished() }
        guard await fixture.reader.gate.waitForEntry() else { await watcher.value; Issue.record("Actual image reader must reach the gate"); return }
        if mode == "cancel" {
            pending.cancel()
        } else if mode == "account" {
            let next = routingSession(owner: UUID().uuidString, endpoint: fixture.session.apiURL)
            fixture.media.configure(session: next, activeEndpoint: next.apiURL)
        } else {
            let route = try #require(URL(string: "https://route-\(UUID().uuidString.lowercased()).invalid/prefix/api"))
            fixture.media.updateRoute(route)
            let updated = try #require(fixture.media.imageRequest(for: fixture.descriptor()))
            #expect(updated.url == nil && updated.imageID != request.imageID)
        }
        fixture.reader.gate.release(); await fixture.reader.gate.waitForReturn(); await watcher.value
        do { _ = try await pending.value; Issue.record("Retired media request must not publish") }
        catch { /* Nuke将fetch取消映射为其错误类型；关键是实际在途读取后失败且没有fallback请求。 */ }
        #expect(fixture.loader.requests.isEmpty && fixture.reader.imageReads == 1)
    }

    /// 同一个已缓存旧request在关联关闭/授权撤销后重用，真实内存中虽有旧图也不能绕过执行期校验。
    @Test(arguments: ["disabled", "permission"])
    func cachedOldRequestCannotReviveInvalidLocalAssociation(_ mode: String) async throws {
        let fixture = try await routingFixture()
        defer { fixture.close() }
        let request = try #require(fixture.media.imageRequest(for: fixture.descriptor()))
        let pipeline = try #require(fixture.media.pipeline)
        let first = try await pipeline.imageTask(with: request).response
        #expect(first.image.size == CGSize(width: 3, height: 2))
        var memoryProbe = request
        memoryProbe.options.remove(.disableMemoryCacheReads)
        #expect(pipeline.cache[memoryProbe]?.image.size == CGSize(width: 3, height: 2))
        if mode == "disabled" {
            let operation = try #require(fixture.matches.setEnabled(false, using: fixture.media.management)); await operation.value
        } else {
            fixture.inventory.authorization = .denied
        }
        #expect(fixture.matches.association(assetID: fixture.assetID, revision: routingRevision) == nil)
        await routingExpectPhotoSourcePending(request, pipeline: pipeline)
        #expect(fixture.reader.imageReads == 1 && fixture.loader.requests.isEmpty)
        // Permission revocation cannot authorize an old wrapper to load either source.
        guard mode == "disabled" else { return }
        // An explicitly disabled preference takes effect only in a newly constructed request.
        let current = try #require(fixture.media.imageRequest(for: fixture.descriptor()))
        let second = try await pipeline.imageTask(with: current).response
        #expect(second.image.size == CGSize(width: 11, height: 7))
        #expect(fixture.reader.imageReads == 1 && fixture.loader.requests.count == 1)
        try routingAssertRemote(fixture.loader.requests, fixture: fixture)
    }

    /// 关闭关联后旧wrapper不能读Photos像素或发布旧缓存；新构造请求才使用显式选择的远端通道。
    @Test func deferredRequestChecksAssociationBeforeTouchingPhotos() async throws {
        let fixture = try await routingFixture()
        defer { fixture.close() }
        let request = try #require(fixture.media.imageRequest(for: fixture.descriptor()))
        let operation = try #require(fixture.matches.setEnabled(false, using: fixture.media.management)); await operation.value
        let pipeline = try #require(fixture.media.pipeline)
        await routingExpectPhotoSourcePending(request, pipeline: pipeline)
        #expect(fixture.reader.imageReads == 0 && fixture.loader.requests.isEmpty)
        let current = try #require(fixture.media.imageRequest(for: fixture.descriptor()))
        let value = try await pipeline.imageTask(with: current).response
        #expect(value.image.size == CGSize(width: 11, height: 7))
        #expect(fixture.reader.imageReads == 0 && fixture.loader.requests.count == 1)
    }

    /// 服务端展示revision变化不否定当前Photos对象；显式通用原片下载仍保持独立远端字节边界。
    @Test(arguments: ["revision", "original"])
    func serverDisplayRevisionsKeepPhotosWhileExplicitOriginalRemainsRemote(_ mode: String) async throws {
        let fixture = try await routingFixture()
        defer { fixture.close() }
        let descriptor = MediaRequestDescriptor(assetID: fixture.assetID, updatedAt: mode == "revision" ? routingRevision.addingTimeInterval(0.001) : routingRevision,
                                                derivative: mode == "original" ? .original : .preview, targetPixels: nil)
        let request = try #require(fixture.media.imageRequest(for: descriptor, useSavedPhotos: false))
        let pipeline = try #require(fixture.media.pipeline)
        _ = try await pipeline.imageTask(with: request).response
        if mode == "revision" {
            #expect(fixture.reader.imageReads == 1 && fixture.loader.requests.isEmpty && request.url == nil)
            #expect(fixture.media.mediaReadOrigin(assetID: fixture.assetID, revision: descriptor.updatedAt) == .devicePhotos)
        } else {
            #expect(fixture.reader.imageReads == 0 && request.url != nil)
            try routingAssertRemote(fixture.loader.requests, fixture: fixture, original: true)
        }
    }

    @Test func strictConfirmedServerOnlyVideoReachesTheImmichPlaybackPath() async throws {
        let fixture = try await routingFixture(video: true, strictPhotoSourcePolicy: true, hasAssociation: false)
        defer { fixture.close() }
        let item = try await fixture.media.localPhotoPlayerItem(assetID: fixture.assetID, revision: routingRevision)
        #expect(item == nil)
        #expect(fixture.matches.permitsImmichFallback(assetID: fixture.assetID, revision: routingRevision))
        #expect(fixture.reader.videoReads == 0)
        let configuration = try fixture.media.videoStreamConfiguration(assetID: fixture.assetID)
        #expect(configuration.url.path.hasSuffix("/video/playback"))
        #expect(fixture.loader.requests.isEmpty)
    }

    /// 普通视频helper返回实际Photos item并记录设备来源，不创建远端视频/图片字节请求。
    @Test func confirmedLocalVideoReturnsCurrentPlayerItem() async throws {
        let fixture = try await routingFixture(video: true)
        defer { fixture.close() }
        let result = try await fixture.media.localPhotoPlayerItem(assetID: fixture.assetID, revision: routingRevision)
        #expect(result === fixture.reader.video && fixture.reader.videoReads == 1 && fixture.loader.requests.isEmpty)
        #expect(fixture.media.mediaReadOrigin(assetID: fixture.assetID, revision: routingRevision) == .devicePhotos)
    }

    /// 真正prepare选择同一本机item；空组合只证明路由身份，不宣称可播放，音频全部由记录替身承接。
    @Test func realVideoPrepareSelectsMatchedCurrentItemWithoutRemoteBytes() async throws {
        let fixture = try await routingFixture(video: true)
        defer { fixture.close() }
        let audio = RoutingAudioSession()
        let playback = VideoPlaybackSession(assetID: fixture.assetID, revision: routingRevision, audioSession: audio)
        defer { playback.close() }
        await playback.prepare(using: fixture.media, autoplay: false)
        #expect(playback.player.currentItem === fixture.reader.video)
        #expect(fixture.reader.videoReads == 1 && fixture.loader.requests.isEmpty)
        #expect(fixture.media.mediaReadOrigin(assetID: fixture.assetID, revision: routingRevision) == .devicePhotos)
        // 现有startPlayback先activate再检查autoplay；只核对替身调用，不改变或绕过生产音频语义。
        #expect(audio.activations.withLock { $0 } == 1)
    }

    /// 视频helper等待期间取消/换号不能交出旧item，关闭关联则明确miss；都不能由helper发远端请求。
    @Test(arguments: ["cancel", "account", "disabled"])
    func lateVideoHelperCannotPublishRetiredItem(_ mode: String) async throws {
        let fixture = try await routingFixture(video: true)
        defer { fixture.close() }
        fixture.reader.holdVideo = true
        let pending = Task { try await fixture.media.localPhotoPlayerItem(assetID: fixture.assetID, revision: routingRevision) }
        let watcher = Task { _ = await pending.result; fixture.reader.gate.finished() }
        guard await fixture.reader.gate.waitForEntry() else { await watcher.value; Issue.record("Actual player helper must reach the gate"); return }
        if mode == "cancel" {
            pending.cancel()
        } else if mode == "account" {
            let next = routingSession(owner: UUID().uuidString, endpoint: fixture.session.apiURL)
            fixture.media.configure(session: next, activeEndpoint: next.apiURL)
        } else {
            let operation = try #require(fixture.matches.setEnabled(false, using: fixture.media.management)); await operation.value
        }
        fixture.reader.gate.release(); await watcher.value
        if mode == "disabled" {
            #expect(try await pending.value == nil)
        } else {
            await #expect(throws: CancellationError.self) { _ = try await pending.value }
        }
        #expect(fixture.loader.requests.isEmpty && fixture.reader.videoReads == 1)
    }

    /// 无关联时的已取消视频prepare也必须先停止，不能因为local helper返回nil继续构造远端播放器。
    @Test func cancelledVideoPrepareWithoutAssociationDoesNotFallBack() async throws {
        let fixture = try await routingFixture(video: true)
        defer { fixture.close() }
        let disable = try #require(fixture.matches.setEnabled(false, using: fixture.media.management)); await disable.value
        let audio = RoutingAudioSession()
        let playback = VideoPlaybackSession(assetID: fixture.assetID, revision: routingRevision, audioSession: audio)
        defer { playback.close() }
        let pending = Task { await playback.prepare(using: fixture.media, autoplay: false) }
        pending.cancel(); await pending.value
        #expect(playback.player.currentItem == nil && fixture.reader.videoReads == 0 && fixture.loader.requests.isEmpty)
        #expect(audio.activations.withLock { $0 } == 0)
    }
}

private nonisolated let routingRevision = Date(timeIntervalSince1970: 100.123)
private nonisolated let routingAssetID = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"

private final nonisolated class RoutingOriginChanges: Sendable {
    private let changes = Mutex(0)
    var count: Int {
        changes.withLock { $0 }
    }

    var isEmpty: Bool {
        count == 0
    }

    func record() {
        changes.withLock { $0 += 1 }
    }
}

/// 每例真实Media/Controller/原子JSON/SQLite依赖均隔离，所有HTTP/Photos来源都只能进入合成适配。
@MainActor private struct RoutingFixture {
    let root: URL
    let media: MediaLibraryController
    let matches: LocalMediaMatchController
    let inventory: RoutingInventory
    let reader: RoutingPhotoReader
    let loader: RoutingDataLoader
    let session: AccountSession
    let profileSession: URLSession
    let exportStore: SQLiteLibraryIndexStore
    let association: LocalMediaAssociation
    let sourceFacts: RoutingSourceFactPersistence?
    let remoteGate: RoutingGate?
    let evidenceServer: RoutingEmptyEvidenceServer?
    var assetID: String {
        routingAssetID
    }

    /// derivative限定实际展示请求，像素刻意超限以观察真实Media入口裁限。
    func descriptor(_ derivative: MediaDerivative = .preview) -> MediaRequestDescriptor {
        .init(assetID: assetID, updatedAt: routingRevision, derivative: derivative, targetPixels: .init(width: 5000, height: 3000))
    }

    /// Retire the private sessions; keep open SQLite files until the test host releases its actors.
    func close() {
        reader.gate.release(); remoteGate?.release(); media.clearAll(); profileSession.invalidateAndCancel()
        if evidenceServer != nil {
            RoutingEvidenceProtocol.remove(host: session.apiURL.host!)
        }
        // Other private stores may still own SQLite handles. Unlinking root here violates
        // SQLite's vnode lifetime; the random test-only directory is left to system tmp cleanup.
    }
}

/// 真实原子保存后按共享匹配协议冷恢复；Reader运行时核对当前Photos身份，不直接设置私有map或强制独立扫描。
@MainActor private func routingFixture(localImage: Bool = true, photosObjectExists: Bool = true, video: Bool = false,
                                       strictPhotoSourcePolicy: Bool = false, hasAssociation: Bool = true, holdRemote: Bool = false) async throws -> RoutingFixture
{
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("LocalRouting-\(UUID())", isDirectory: true)
    let endpoint = URL(string: "https://routing-\(UUID().uuidString.lowercased()).invalid/prefix/api")!
    let session = routingSession(owner: UUID().uuidString, endpoint: endpoint)
    let scope = MediaAccountScope(session: session)
    let identity = LocalPhotoIdentity(localIdentifier: "synthetic-local-current", modificationDate: Date(timeIntervalSince1970: 15), mediaKind: video ? .video : .image)
    let snapshot = LocalPhotoSnapshot(identity: identity, creationDate: Date(timeIntervalSince1970: 10), adjustmentTime: nil, hasAdjustments: false,
                                      latitude: nil, longitude: nil, pixelWidth: 64, pixelHeight: 48, duration: video ? 2 : 0, mediaSubtypes: 0,
                                      resources: [.init(type: video ? 2 : 1, role: video ? .originalVideo : .originalPhoto,
                                                        originalFilename: video ? "synthetic.mov" : "synthetic.jpg", uniformTypeIdentifier: video ? "com.apple.quicktime-movie" : "public.jpeg", pixelWidth: 64, pixelHeight: 48)],
                                      cloudIdentity: .resolved("routing:complete-opaque"))
    let assetID = try #require(UUID(uuidString: routingAssetID))
    let ownerID = try #require(UUID(uuidString: session.userID))
    let asset = LocalMediaRemoteAsset(id: assetID, ownerId: ownerID, type: video ? "VIDEO" : "IMAGE",
                                      isTrashed: false, isOffline: false, isEdited: false, checksum: Data(repeating: 0xAA, count: 20).base64EncodedString(), updatedAt: routingRevision)
    let association = try #require(LocalMediaAssociation.verified(remote: asset, requestedID: asset.id, ownerID: session.userID, local: identity, source: .mobileMetadata))
    let store = LocalMediaAssociationStore(directory: root.appendingPathComponent("matches"))
    let saved = try await store.save(.init(scope: scope, enabled: true, access: .full, associations: hasAssociation ? [association] : [], followsBackup: true), scope: scope, permit: LocalMediaSavePermit())
    #expect(saved)
    let inventory = RoutingInventory(id: identity.localIdentifier)
    let remote = RoutingRemote(asset: asset)
    let sourceFacts = hasAssociation ? nil : RoutingSourceFactPersistence(scope: scope)
    let displayPersistence: any LocalPhotoDisplayAssociationPersisting = if let sourceFacts {
        sourceFacts
    } else {
        LocalPhotoDisplayAssociationStore(directory: root.appendingPathComponent("display-matches"))
    }
    let evidenceServer = hasAssociation ? nil : RoutingEmptyEvidenceServer(ownerID: session.userID, type: video ? "VIDEO" : "IMAGE")
    if let evidenceServer {
        RoutingEvidenceProtocol.install(evidenceServer, host: endpoint.host!)
    }
    let matches = LocalMediaMatchController(inventory: inventory, metadata: RoutingMetadata(snapshot: snapshot), checksum: RoutingChecksum(),
                                            remote: remote, persistence: store,
                                            displayPersistence: displayPersistence,
                                            observeChanges: false, strictPhotoSourcePolicy: strictPhotoSourcePolicy)
    let reader = RoutingPhotoReader(localImage: localImage, objectExists: photosObjectExists, inventory: inventory)
    let remotePNG = try #require(reader.remoteSizedImage.pngData())
    let remoteGate = holdRemote ? RoutingGate() : nil
    let loader = RoutingDataLoader(image: remotePNG, gate: remoteGate)
    let transfers = LibraryTransferQueue(rootURL: root.appendingPathComponent("transfers"), nativeTasksProvider: { [] }, sessionIdentifier: "io.github.espeonblue.routing-unused-\(UUID())")
    let exportStore = SQLiteLibraryIndexStore(databaseURL: root.appendingPathComponent("unused.sqlite"))
    let exports = MediaExportController(store: exportStore, photos: RoutingNoExports(), transfers: transfers)
    let profileConfiguration = URLSessionConfiguration.ephemeral
    profileConfiguration.protocolClasses = [RoutingProfileProtocol.self]
    let profileSession = URLSession(configuration: profileConfiguration)
    let management = LibraryManagementController(configurationFactory: {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [RoutingEvidenceProtocol.self]
        return configuration
    })
    let media = MediaLibraryController(imageDataLoader: loader, exports: exports, localMediaMatches: matches, localPhotoReader: reader, profileImageSession: profileSession, management: management)
    media.configure(session: session, activeEndpoint: endpoint)
    let restore = try #require(matches.restoreAndRefresh(using: media.management, scope: scope)); await restore.value
    #expect(matches.association(assetID: routingAssetID, revision: routingRevision) == (hasAssociation ? association : nil))
    let restoredCalls = await remote.calls
    #expect(matches.enabled && matches.followsBackup && restoredCalls.isEmpty)
    return .init(root: root, media: media, matches: matches, inventory: inventory, reader: reader, loader: loader, session: session, profileSession: profileSession, exportStore: exportStore, association: association, sourceFacts: sourceFacts, remoteGate: remoteGate, evidenceServer: evidenceServer)
}

/// owner/endpoint全部合成，namespace独占；版本与正常根路由保持真实账号形状。
private nonisolated func routingSession(owner: String, endpoint: URL) -> AccountSession {
    .init(apiURL: endpoint, accessToken: "synthetic-routing", userID: owner, userEmail: "routing@example.invalid", name: "Synthetic",
          isAdmin: false, serverVersion: .init(major: 3, minor: 4, patch: 2, prerelease: nil))
}

/// 展示GET必须edited=true，显式原图GET不得附加edited；检查DataLoader实际收到的请求。
@MainActor private func routingAssertRemote(_ requests: [URLRequest], fixture: RoutingFixture, original: Bool = false, derivative: MediaDerivative = .preview) throws {
    let request = try #require(requests.first)
    let url = try #require(request.url)
    #expect(requests.count == 1 && request.httpMethod == "GET")
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-routing")
    #expect(url.host == fixture.session.apiURL.host && url.path == "/prefix/api/assets/\(routingAssetID)/\(original ? "original" : "thumbnail")")
    #expect(url.query == (original ? nil : "size=\(derivative == .thumbnail ? "thumbnail" : "preview")&edited=true"))
}

/// A strict Photos miss must be the actual resourceUnavailable boundary, never an arbitrary
/// cancellation, decoder, URL, fixture or authentication error hidden by a generic catch.
@MainActor private func routingExpectUnavailable(_ request: ImageRequest, pipeline: ImagePipeline) async {
    do {
        _ = try await pipeline.imageTask(with: request).response
        Issue.record("An existing but unreadable Photos object must not publish pixels or fall back to Immich.")
    } catch {
        guard let failure = error as? ImagePipeline.Error, let underlying = failure.dataLoadingError else {
            Issue.record("Expected Nuke dataLoadingFailed wrapping resourceUnavailable."); return
        }
        let urlError = underlying as NSError
        #expect(urlError.domain == NSURLErrorDomain && urlError.code == URLError.resourceUnavailable.rawValue)
    }
}

/// A retired lease rejects the old request before pixels, including cached pixels, can publish.
@MainActor private func routingExpectPhotoSourcePending(_ request: ImageRequest, pipeline: ImagePipeline) async {
    do {
        _ = try await pipeline.imageTask(with: request).response
        Issue.record("A retired Photos lease must not publish pixels or load Immich.")
    } catch {
        guard let failure = error as? ImagePipeline.Error else {
            Issue.record("Expected Nuke dataLoadingFailed wrapping photoSourceNotConfirmed."); return
        }
        #expect((failure.dataLoadingError as? LocalPhotoDisplayEvidencePending) == .photoSourceNotConfirmed)
    }
}

/// 当前授权清单完全合成；只允许既有full访问，不在测试触碰系统权限。
@MainActor private final class RoutingInventory: LocalPhotoInventoryReading {
    var authorization = LocalPhotoLibraryAccess.full
    let id: String
    /// id是本例唯一Photos身份。
    init(id: String) {
        self.id = id
    }

    /// 自动恢复不应请求权限，若误入此路径明确记录失败。
    func requestAuthorization() async -> LocalPhotoLibraryAccess {
        Issue.record("Routing restoration must not request permission"); return authorization
    }

    /// 真实Controller决定分批/取消，本fixture只提供一个公开身份。
    func localIdentifiers(validateContext: @MainActor () throws -> Void) async throws -> [String] {
        try validateContext(); return [id]
    }
}

/// 唯一稳定快照提供给真实领域匹配器，不预设Controller中的关联map。
@MainActor private struct RoutingMetadata: LocalPhotoMetadataReading {
    let snapshot: LocalPhotoSnapshot
    /// 仅返回实际请求的当前身份，调用方代际检查照常执行。
    func snapshots(for ids: [String], validateContext: @MainActor () throws -> Void) async throws -> [LocalPhotoSnapshot] {
        try validateContext(); return ids.contains(snapshot.identity.localIdentifier) ? [snapshot] : []
    }
}

/// 元数据路径已足够确认，任何哈希读取表示fixture/路由误入额外资源请求。
@MainActor private struct RoutingChecksum: LocalPhotoChecksumReading {
    /// 来源为合成snapshot；不能在测试隐式请求系统原片或凭空制造哈希证明。
    func checksum(for _: LocalPhotoSnapshot, validateContext _: @MainActor () throws -> Void) async throws -> LocalPhotoChecksumOutcome {
        Issue.record("Confirmed metadata must not read checksum bytes"); return .insufficient(.notLocallyAvailable)
    }
}

/// metadata/fresh详情只替换只读来源，所有owner/type/revision和恢复发布逻辑仍由真实Controller执行。
private actor RoutingRemote: LocalMediaMatchingReading {
    let asset: LocalMediaRemoteAsset
    private(set) var calls: [String] = []
    /// asset为合成同账号资源，fresh读取逐次记录。
    init(asset: LocalMediaRemoteAsset) {
        self.asset = asset
    }

    /// 完整opaque ID和创建时间与公开本机快照一致。
    func localMediaMetadata(cloudIDs _: Set<String>) async throws -> [LocalMediaRemoteMetadataRecord] {
        calls.append("metadata")
        return [.init(assetID: asset.id, value: Data(#"{"iCloudId":"routing:complete-opaque","createdAt":"1970-01-01T00:00:10Z"}"#.utf8))]
    }

    /// 返回新鲜资源数据，不读取真实client或媒体。
    func localMediaAsset(_: String) async throws -> LocalMediaRemoteAsset {
        calls.append("asset"); return asset
    }

    /// 任何checksum请求都为意外，不把它变成上传或mock成功。
    func lookupLocalMediaChecksums(_: [LocalMediaChecksumQuery]) async throws -> [LocalMediaChecksumLookup] {
        Issue.record("Unexpected checksum lookup"); throw CancellationError()
    }
}

/// 模拟原生媒体回调可跨账号迟到；取消遵守真实PhotoReader契约，账号变化则交由真实Media入口复核。
@MainActor private final class RoutingPhotoReader: LocalPhotoMediaReading {
    let local: UIImage
    let remoteSizedImage: UIImage
    let video = AVPlayerItem(asset: AVMutableComposition())
    let returnsImage: Bool
    let objectExists: Bool
    let inventory: RoutingInventory
    let gate = RoutingGate()
    var holdImage = false
    var thumbnailVersion: String?
    private(set) var freshSourceVersionReads = 0
    var returnsOriginal = false
    private(set) var originalReads = 0
    var holdVideo = false
    private(set) var imageReads = 0
    private(set) var videoReads = 0
    private(set) var lastPixels: MediaPixelSize?
    func currentIdentity(for expected: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) throws -> LocalPhotoIdentity? {
        try Task.checkCancellation(); try validateContext()
        return canReadCurrentObject ? expected : nil
    }

    private var canReadCurrentObject: Bool {
        objectExists && (inventory.authorization == .full || inventory.authorization == .limited)
    }

    func original(for _: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) async throws -> UIImage? {
        try Task.checkCancellation(); try validateContext()
        originalReads += 1
        return canReadCurrentObject && returnsOriginal ? local : nil
    }

    func thumbnailSourceVersion(for _: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) throws -> String? {
        try Task.checkCancellation(); try validateContext()
        freshSourceVersionReads += 1
        return canReadCurrentObject ? thumbnailVersion : nil
    }

    /// The fixture's version is already an in-memory observation; request construction must use this path.
    func cachedThumbnailSourceVersion(for _: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) throws -> String? {
        try Task.checkCancellation(); try validateContext()
        return canReadCurrentObject ? thumbnailVersion : nil
    }

    /// localImage决定当前本机是否miss，像素颜色/尺寸完全合成，不使用PhotoKit。
    init(localImage: Bool, objectExists: Bool, inventory: RoutingInventory) {
        returnsImage = localImage; self.objectExists = objectExists; self.inventory = inventory
        local = Self.image(width: 3, height: 2); remoteSizedImage = Self.image(width: 11, height: 7)
    }

    /// 先检查实际调用方context，再有意允许迟到结果，避免fixture替Media提前吞掉旧值。
    func image(for _: LocalPhotoIdentity, targetPixels: MediaPixelSize, validateContext: @MainActor () throws -> Void) async throws -> UIImage? {
        try validateContext(); imageReads += 1; lastPixels = targetPixels
        defer { gate.didReturn() }
        if holdImage {
            await gate.hold()
        }
        try Task.checkCancellation()
        return canReadCurrentObject && returnsImage ? local : nil
    }

    /// 返回Photos current形状的空组合item；不会播放文件，迟到值由真实Media helper再次检查。
    func playerItem(for _: LocalPhotoIdentity, validateContext: @MainActor () throws -> Void) async throws -> AVPlayerItem? {
        try validateContext(); videoReads += 1
        if holdVideo {
            await gate.hold()
        }
        return canReadCurrentObject ? video : nil
    }

    /// 以scale1生成独立可观测尺寸，避免屏幕scale造成期待值与产品实现耦合。
    private static func image(width: CGFloat, height: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat(); format.scale = 1; format.opaque = true
        return UIGraphicsImageRenderer(size: .init(width: width, height: height), format: format).image { UIColor.red.setFill(); $0.fill(.init(x: 0, y: 0, width: width, height: height)) }
    }
}

/// 真实媒体读取已进入才报告成功；操作若先结束返回false，释放信号可在continuation安装前安全保存。
@MainActor private final class RoutingGate {
    private var pending: CheckedContinuation<Void, Never>?
    private var observer: CheckedContinuation<Bool, Never>?
    private var entered = false
    private var released = false
    private var completed = false
    private var returned = false
    private var returnObserver: CheckedContinuation<Void, Never>?
    /// 对应实际媒体方法调用点，不使用sleep推断已到达。
    func hold() async {
        entered = true; observer?.resume(returning: true); observer = nil; if !released {
            await withCheckedContinuation { pending = $0 }
        }
    }

    /// 提前结束的请求不能假装进入门禁。
    func waitForEntry() async -> Bool {
        if entered {
            return true
        }; if completed {
            return false
        }; return await withCheckedContinuation { observer = $0 }
    }

    /// 操作真正结束时唤醒失败等待者。
    func finished() {
        completed = true; observer?.resume(returning: false); observer = nil
    }

    /// 真实fake reader函数退出才报告，不能只依赖Nuke外层Task提前取消就断言迟到读取已经收尾。
    func didReturn() {
        returned = true; returnObserver?.resume(); returnObserver = nil
    }

    /// 本机gate已进入且显式release后，等待读取函数实际执行到退出路径。
    func waitForReturn() async {
        if !returned {
            await withCheckedContinuation { returnObserver = $0 }
        }
    }

    /// 放行一次真实旧值，同时保护早释放情况。
    func release() {
        released = true; pending?.resume(); pending = nil
    }
}

/// 只响应实际Nuke DataLoading接口；所有字节均本地PNG，任何请求都被计数且不会转发到网络。
private final nonisolated class RoutingDataLoader: DataLoading, @unchecked Sendable {
    private let image: Data
    private let gate: RoutingGate?
    private let recorded = Mutex<[URLRequest]>([])
    /// image是合成PNG，init没有请求副作用。
    init(image: Data, gate: RoutingGate? = nil) {
        self.image = image; self.gate = gate
    }

    /// 并发安全快照，不在测试中预先计算产品是否应回源。
    var requests: [URLRequest] {
        recorded.withLock { $0 }
    }

    /// request为真正fallback交给Nuke的请求；返回实际可解码字节和本例取消令牌。
    func loadData(with request: URLRequest, didReceiveData: @escaping @Sendable (Data, URLResponse) -> Void, completion: @escaping @Sendable (Error?) -> Void) -> any Cancellable {
        recorded.withLock { $0.append(request) }
        guard let url = request.url else { completion(URLError(.badURL)); return RoutingCancellation() }
        if let gate {
            let task = Task { @MainActor [image] in
                await gate.hold()
                defer { gate.didReturn() }
                guard !Task.isCancelled else { completion(CancellationError()); return }
                didReceiveData(image, URLResponse(url: url, mimeType: "image/png", expectedContentLength: image.count, textEncodingName: nil))
                completion(nil)
            }
            return RoutingHeldDataCancellation(task: task)
        }
        didReceiveData(image, URLResponse(url: url, mimeType: "image/png", expectedContentLength: image.count, textEncodingName: nil)); completion(nil)
        return RoutingCancellation()
    }
}

/// 无延迟网络/后台任务的同步字节来源取消令牌。
private nonisolated struct RoutingCancellation: Cancellable {
    /// 同步数据源已经完成，没有可取消的外部任务。
    func cancel() {}
}

/// 按实例注入给头像URLSession，只有合成profile路径返回404；其余一律失败，不安装全局协议或转发请求。
private final nonisolated class RoutingProfileProtocol: URLProtocol, @unchecked Sendable {
    /// 所有会话请求都截住，错误URL不能泄漏到真实网络。
    override class func canInit(with _: URLRequest) -> Bool {
        true
    }

    /// 原样保留请求，禁止fixture修正路由。
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    /// 原头像机制可正常完成404；没有媒体字节、凭据输出或磁盘profile保存。
    override func startLoading() {
        guard let url = request.url, url.host?.hasSuffix(".invalid") == true, request.httpMethod == "GET", url.path.hasSuffix("/profile-image"),
              let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed); client?.urlProtocolDidFinishLoading(self)
    }

    /// 本协议没有延迟工作，取消后也没有其他callback来源。
    override func stopLoading() {}
}

/// 普通媒体入口的导出依赖完全隔离且没有任何回执；误触Photos写入必须失败。
private actor RoutingNoExports: MediaPhotosWriting {
    /// 导出授权不属于浏览验收。
    func authorize() async throws {
        throw CancellationError()
    }

    /// 不创建系统相簿。
    func album(savedID _: String?) async throws -> String {
        throw CancellationError()
    }

    /// 不做真LivePhoto读取或配对。
    func validateLivePhoto(still _: URL, motion _: URL) async throws {
        throw CancellationError()
    }

    /// 永不上传、导出或写Photos。
    func save(job _: MediaExportJob, file _: URL, motion _: URL?, albumID _: String) async throws -> MediaPhotosReceipt {
        throw CancellationError()
    }

    /// 空真实journal没有可校验回执，不访问系统库。
    func verifiedKeys(_: [MediaPhotosReceipt]) async -> MediaPhotosVerification {
        .init(verified: [])
    }

    /// 浏览回退没有Saved Photos副本。
    func localImageData(receipt _: MediaPhotosReceipt) async throws -> Data? {
        nil
    }

    /// 浏览回退没有Saved Photos视频。
    func localVideoAsset(receipt _: MediaPhotosReceipt) async throws -> AVURLAsset? {
        nil
    }
}

/// 已取消prepare不应激活真实音频会话，次数仍由真实VideoPlaybackSession调用决定。
private final nonisolated class RoutingAudioSession: ViewerAudioSessionControlling {
    let activations = Mutex(0)
    /// 只记次数，不配置系统音频。
    func activate() async throws {
        activations.withLock { $0 += 1 }
    }

    /// 不触碰全局AVAudioSession。
    func deactivate() {}
}

/// Small display-persistence seam; durable SQLite fact isolation is covered by its own store suite.
private actor RoutingSourceFactPersistence: LocalPhotoDisplayAssociationPersisting {
    let scope: MediaAccountScope
    private var links: [UUID: LocalMediaAssociation] = [:]
    private var facts: [UUID: LocalPhotoDisplaySourceFact] = [:]
    var savedFacts: [LocalPhotoDisplaySourceFact] {
        Array(facts.values)
    }

    init(scope: MediaAccountScope) {
        self.scope = scope
    }

    func load(scope: MediaAccountScope, access: LocalPhotoLibraryAccess) throws -> [LocalMediaAssociation] {
        scope == self.scope && access == .full ? Array(links.values) : []
    }

    func merge(_ value: LocalMediaAssociation, scope: MediaAccountScope, access: LocalPhotoLibraryAccess, permit: LocalMediaSavePermit) throws -> Bool {
        guard scope == self.scope, access == .full else { return false }
        return try permit.writeIfCurrent { links[value.remoteID] = value; facts.removeValue(forKey: value.remoteID) }
    }

    func remove(_ id: UUID, scope: MediaAccountScope, permit: LocalMediaSavePermit) throws -> Bool {
        guard scope == self.scope else { return false }
        return try permit.writeIfCurrent { links.removeValue(forKey: id); facts.removeValue(forKey: id) }
    }

    func lookupSourceFacts(assetIDs: [UUID], scope: MediaAccountScope, access: LocalPhotoLibraryAccess) throws -> [LocalPhotoDisplaySourceFact] {
        guard scope == self.scope else { return [] }
        return assetIDs.compactMap { links[$0] == nil && facts[$0]?.access == access ? facts[$0] : nil }
    }

    func saveSourceFact(_ fact: LocalPhotoDisplaySourceFact, scope: MediaAccountScope, permit: LocalMediaSavePermit) throws -> Bool {
        guard scope == self.scope, links[fact.assetID] == nil else { return false }
        return try permit.writeIfCurrent { facts[fact.assetID] = fact }
    }

    func removeSourceFacts(ids: [UUID], scope: MediaAccountScope, permit: LocalMediaSavePermit) throws -> Bool {
        guard scope == self.scope else { return false }
        return try permit.writeIfCurrent { for id in ids {
            facts.removeValue(forKey: id)
        } }
    }
}

/// Host-scoped URLProtocol feeds the real management client; it never accepts another fixture's host.
private final nonisolated class RoutingEmptyEvidenceServer: Sendable {
    let ownerID: String
    let type: String
    private let recorded = Mutex<[String]>([])
    var requests: [String] {
        recorded.withLock { $0 }
    }

    init(ownerID: String, type: String = "IMAGE") {
        self.ownerID = ownerID
        self.type = type
    }

    func response(_ request: URLRequest) throws -> Data {
        guard request.httpMethod == "GET", request.value(forHTTPHeaderField: "Authorization") == "Bearer synthetic-routing",
              let path = request.url?.path else { throw URLError(.userAuthenticationRequired) }
        let assetPath = "/prefix/api/assets/" + routingAssetID
        if path == assetPath {
            recorded.withLock { $0.append("asset") }
            return try JSONSerialization.data(withJSONObject: ["id": routingAssetID, "ownerId": ownerID, "type": type,
                                                               "isTrashed": false, "isOffline": false, "isEdited": false,
                                                               "checksum": Data(repeating: 0xAA, count: 20).base64EncodedString(),
                                                               "createdAt": "1970-01-01T00:03:20Z", "fileCreatedAt": "1970-01-01T00:03:20Z", "updatedAt": "1970-01-01T00:05:00Z"])
        }
        guard path == assetPath + "/metadata" else { throw URLError(.unsupportedURL) }
        recorded.withLock { $0.append("metadata") }
        return Data("[]".utf8)
    }
}

private final nonisolated class RoutingEvidenceProtocol: URLProtocol, @unchecked Sendable {
    private static let servers = Mutex<[String: RoutingEmptyEvidenceServer]>([:])
    static func install(_ server: RoutingEmptyEvidenceServer, host: String) {
        servers.withLock { $0[host] = server }
    }

    static func remove(host: String) {
        servers.withLock { $0.removeValue(forKey: host) }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        servers.withLock { $0[request.url?.host ?? ""] != nil }
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        do {
            guard let url = request.url, let server = Self.servers.withLock({ $0[url.host ?? ""] }) else { throw URLError(.unsupportedURL) }
            let data = try server.response(request)
            guard let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"]) else { throw URLError(.badServerResponse) }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }

    override func stopLoading() {}
}

private nonisolated struct RoutingHeldDataCancellation: Cancellable {
    let task: Task<Void, Never>
    func cancel() {
        task.cancel()
    }
}
