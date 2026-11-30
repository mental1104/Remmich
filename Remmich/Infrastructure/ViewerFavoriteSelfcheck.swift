#if DEBUG
    import CoreGraphics
    import Foundation
    import Synchronization

    /// 合成域名上的真实管理客户端与收藏控制器；不修改任何真实照片的喜欢状态。
    enum ViewerFavoriteSelfcheck {
        @MainActor static func run() async throws -> [String: Bool] {
            FavoriteFixtureProtocol.reset()
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [FavoriteFixtureProtocol.self]
            let account = AccountSession(apiURL: URL(string: "https://favorite-fixture.invalid/api")!, accessToken: "synthetic",
                                         userID: FavoriteFixtureProtocol.owner, userEmail: "fixture@example.invalid", name: "Fixture", isAdmin: false,
                                         serverVersion: .init(major: 3, minor: 4, patch: 2, prerelease: nil))
            let manager = LibraryManagementController(configurationFactory: { config })
            manager.configure(session: account, endpoint: account.apiURL)
            defer { manager.configure(session: nil, endpoint: nil) }
            let asset = TimelineAssetSummary(id: FavoriteFixtureProtocol.id, ownerID: account.userID, capturedAt: .now,
                                             uploadedAt: .now, localOffsetHours: 0, mediaKind: .image, durationMilliseconds: nil,
                                             aspectRatio: 1, isFavorite: false, visibility: .timeline, livePhotoVideoID: nil,
                                             stack: nil, projectionType: nil, thumbhash: nil, thumbnailRevision: .now)
            let controller = ViewerFavoriteController()
            await controller.refresh(asset, manager: manager, local: nil)
            var checks = ["freshFavoriteRead": controller.values[asset.id] == false]
            await controller.toggle(asset, manager: manager, local: nil)
            checks["likeVerified"] = controller.value(for: asset) && FavoriteFixtureProtocol.snapshot().favorite
            await controller.toggle(asset, manager: manager, local: nil)
            checks["unlikeVerified"] = !controller.value(for: asset) && !FavoriteFixtureProtocol.snapshot().favorite
            let gate = AsyncStream<Void>.makeStream()
            let holding = Task { try await manager.perform(publishChange: false) { _ in
                for await _ in gate.stream {
                    break
                }
                return true
            } }
            while !manager.busy {
                await Task.yield()
            }
            await controller.toggle(asset, manager: manager, local: nil)
            checks["favoriteDoesNotWaitForBackup"] = manager.busy && controller.value(for: asset) && FavoriteFixtureProtocol.snapshot().favorite
            gate.continuation.finish()
            _ = try await holding.value
            await controller.toggle(asset, manager: manager, local: nil)
            FavoriteFixtureProtocol.mode(.reject)
            await controller.toggle(asset, manager: manager, local: nil)
            checks["httpFailureDoesNotFakeSuccess"] = controller.error != nil && !controller.value(for: asset)
            FavoriteFixtureProtocol.mode(.foreign)
            let before = FavoriteFixtureProtocol.snapshot().puts
            await controller.toggle(asset, manager: manager, local: nil)
            checks["foreignOwnerNeverWritten"] = controller.error != nil && FavoriteFixtureProtocol.snapshot().puts == before
            FavoriteFixtureProtocol.mode(.discard)
            await controller.toggle(asset, manager: manager, local: nil)
            checks["readbackMismatchDoesNotFakeSuccess"] = controller.error != nil && !controller.value(for: asset)
            checks["favoriteOnlyPayload"] = FavoriteFixtureProtocol.snapshot().invalidBodies == 0
            controller.reset()
            checks["contextResetDropsOldState"] = controller.values.isEmpty && !controller.busy && controller.error == nil
            checks["quickUpRevealsInfo"] = AssetViewerInfoGesture.targetVisibility(shown: false, translation: -22, predicted: -120)
            checks["quickDownCollapsesInfo"] = !AssetViewerInfoGesture.targetVisibility(shown: true, translation: 24, predicted: 120)
            checks["smallDragKeepsInfo"] = AssetViewerInfoGesture.targetVisibility(shown: true, translation: 5, predicted: 12)
            checks["invalidDragKeepsState"] = !AssetViewerInfoGesture.targetVisibility(shown: false, translation: .nan, predicted: -120)
            let rect = CGRect(x: 0, y: 0, width: 400, height: 400)
            checks["infoImageDragCollapsesBeforeExit"] = AssetViewerVerticalDragRouting.resolve(lockedRoute: nil, translationHeight: 80,
                                                                                                startLocation: CGPoint(x: 100, y: 100), mediaRect: rect, showsInfo: true) == .infoPanel
            checks["infoScrollKeepsOwnership"] = AssetViewerVerticalDragRouting.resolve(lockedRoute: nil, translationHeight: 80,
                                                                                        startLocation: CGPoint(x: 100, y: 500), mediaRect: rect, showsInfo: true, infoScrollDismissalBlocked: true) == .infoScroll
            checks["shortDownwardDragDoesNotExit"] = !AssetViewerDismissalGeometry.shouldComplete(translationHeight: 27, predictedEndTranslationHeight: 200)
            checks["intentionalDownwardFlickExits"] = AssetViewerDismissalGeometry.shouldComplete(translationHeight: 48, predictedEndTranslationHeight: 220)
            checks["longDownwardDragExits"] = AssetViewerDismissalGeometry.shouldComplete(translationHeight: 100, predictedEndTranslationHeight: 100)
            return checks
        }
    }

    private final nonisolated class FavoriteFixtureProtocol: URLProtocol, @unchecked Sendable {
        static let id = "10000000-0000-4000-8000-000000000001"
        static let owner = "10000000-0000-4000-8000-000000000002"
        enum Mode { case normal, reject, foreign, discard }
        struct State { var favorite = false; var puts = 0; var invalidBodies = 0; var mode = Mode.normal }
        private static let state = Mutex(State())
        static func reset() {
            state.withLock { $0 = State() }
        }

        static func mode(_ mode: Mode) {
            state.withLock { $0.mode = mode }
        }

        static func snapshot() -> State {
            state.withLock { $0 }
        }

        override class func canInit(with request: URLRequest) -> Bool {
            request.url?.host == "favorite-fixture.invalid"
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest {
            request
        }

        override func stopLoading() {}
        override func startLoading() {
            let reply: (Int, Data) = Self.state.withLock { value in
                do {
                    guard request.url?.path == "/api/assets/" + Self.id else { return (404, Data()) }
                    if request.httpMethod == "PUT" {
                        value.puts += 1
                        if value.mode == .reject {
                            return (503, Data())
                        }
                        var data = request.httpBody
                        if data == nil, let stream = request.httpBodyStream {
                            stream.open(); defer { stream.close() }
                            var bytes = Data(), buffer = [UInt8](repeating: 0, count: 4096)
                            while stream.hasBytesAvailable {
                                let n = stream.read(&buffer, maxLength: buffer.count); if n <= 0 {
                                    break
                                }; bytes.append(contentsOf: buffer.prefix(n))
                            }
                            data = bytes
                        }
                        guard let data, let body = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                              Set(body.keys) == ["isFavorite"], let favorite = body["isFavorite"] as? Bool
                        else {
                            value.invalidBodies += 1; return (400, Data())
                        }
                        if value.mode != .discard {
                            value.favorite = favorite
                        }
                    }
                    let body: [String: Any] = ["id": Self.id, "ownerId": value.mode == .foreign ? "10000000-0000-4000-8000-000000000003" : Self.owner,
                                               "isFavorite": value.favorite, "visibility": "timeline", "isTrashed": false, "type": "IMAGE", "originalFileName": "fixture.jpg"]
                    return try (200, JSONSerialization.data(withJSONObject: body))
                } catch { return (500, Data()) }
            }
            guard let url = request.url, let response = HTTPURLResponse(url: url, statusCode: reply.0, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]) else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.1)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
#endif
