//
//  RemmichTests.swift
//  RemmichTests
//
//  Created by Ender Wang on 9/25/26.
//

import AVFoundation
import AVKit
import Foundation
import Nuke
import SwiftUI
import Testing
import UIKit
@testable import Remmich

struct RemmichTests {
    @Test(arguments: ["warm", "authentication", "network"]) @MainActor
    func transferImportsReuseRoutesAndOnlyRecoverWhenRequired(mode: String) async {
        let session = AccountSession(apiURL: AccountSession.fixture.apiURL, accessToken: "fixture-transfer",
                                     userID: "transfer-\(UUID().uuidString)", userEmail: "test@example.com", name: "Test",
                                     isAdmin: false, serverVersion: AccountSession.fixture.serverVersion)
        let service = RouteRestoreService(reachableEndpoints: [session.apiURL])
        let controller = AppSessionController(transfers: nil, service: service, sessionStore: MemorySessionStore(session: session),
                                              profileStore: ConnectionProfileStore(suiteName: "TransferLifecycle-\(UUID().uuidString)"),
                                              networkMonitoringEnabled: false, pathChangeDebounce: .milliseconds(1))
        controller.handleBackgroundTransition()
        let owner = LibraryTransferOwner(session: session, endpoint: session.apiURL)
        let initial = LibraryTransferDelivery(owner: owner, revision: 1, hasReadyResponses: true,
                                              hasIndexWork: false, requiresRouteValidation: false)
        let coldID = UUID()
        _ = await controller.performTransferReconciliation(id: coldID, delivery: initial)
        controller.endBackgroundSync(id: coldID)
        #expect(await service.validatedEndpoints == [session.apiURL])
        #expect(controller.libraryIndex.startedAt == nil)
        if mode == "network" {
            await controller.handleNetworkPathChange(usesWiFi: true)
            await controller.handleNetworkPathChange(usesWiFi: false)
        }
        let warm = LibraryTransferDelivery(owner: owner, revision: 2, hasReadyResponses: true,
                                           hasIndexWork: false, requiresRouteValidation: mode == "authentication")
        let warmID = UUID()
        _ = await controller.performTransferReconciliation(id: warmID, delivery: warm)
        controller.endBackgroundSync(id: warmID)
        let validatedEndpoints = await service.validatedEndpoints
        #expect(validatedEndpoints.count == (mode == "warm" ? 1 : 2))
        #expect(controller.libraryIndex.startedAt == nil)
        #expect(!controller.libraryIndex.hasActiveSyncWork)
        await controller.signOut()
    }

    @Test @MainActor func headlessSessionWaitsForForegroundResourcesBeforePresentingContent() async {
        let controller = AppSessionController(
            transfers: nil,
            service: RouteRestoreService(reachableEndpoints: []),
            sessionStore: MemorySessionStore(session: .fixture),
            profileStore: ConnectionProfileStore(suiteName: "BackgroundSync-\(UUID().uuidString)"),
            networkMonitoringEnabled: false
        )
        controller.handleBackgroundTransition()
        let id = UUID()
        #expect(await controller.performBackgroundSync(id: id, kind: .refresh) == false)
        controller.endBackgroundSync(id: id)
        guard case .signedIn = controller.state else {
            Issue.record("Expected the headless launch to restore the signed-in session")
            return
        }
        #expect(!controller.foregroundResourcesReady)
        #expect(controller.media.pipeline == nil)
        await controller.start()
        #expect(controller.foregroundResourcesReady)
        #expect(controller.media.pipeline != nil)
    }

    /// processing冷恢复只绑定已验证管理账号/路由；无需前台Media pipeline，也不因无后台同意访问照片。
    @Test(.timeLimit(.minutes(1))) @MainActor
    func headlessProcessingBindsManagementWithoutStartingForegroundMedia() async throws {
        let endpoint = try #require(URL(string: "https://headless-backup-\(UUID().uuidString.lowercased()).invalid/api"))
        let session = AccountSession(apiURL: endpoint, accessToken: "synthetic-headless", userID: UUID().uuidString,
                                     userEmail: "synthetic@example.invalid", name: "Synthetic", isAdmin: false,
                                     serverVersion: AccountSession.fixture.serverVersion)
        let scope = MediaAccountScope(session: session)
        let root = FileManager.default.temporaryDirectory.appending(path: "HeadlessBackup-\(UUID())", directoryHint: .isDirectory)
        let suite = "HeadlessBackup-\(UUID())"
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let index = SQLiteLibraryIndexStore(databaseURL: root.appending(path: "index.sqlite"))
        // 限定所有索引GET为合成空列表；不允许此冷会话回归访问真实服务。
        let source = ImmichTimelineRepository(readLoader: { request, _ in
            let url = try #require(request.url)
            return try (Data("[]".utf8), #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                                                  headerFields: ["Content-Type": "application/json"])))
        })
        let controller = AppSessionController(transfers: nil, service: RouteRestoreService(reachableEndpoints: [endpoint]),
                                              sessionStore: MemorySessionStore(session: session), profileStore: ConnectionProfileStore(suiteName: suite),
                                              libraryIndexStore: index, libraryIndexPreferences: preferences, networkMonitoringEnabled: false, timeline: source)
        #expect(controller.media.scope == nil && controller.media.pipeline == nil && controller.media.management.client == nil)
        controller.handleBackgroundTransition()
        let id = UUID()
        _ = await controller.performBackgroundSync(id: id, kind: .processing)
        controller.endBackgroundSync(id: id)
        #expect(controller.media.management.backupScope == scope)
        #expect(controller.media.management.client?.apiURL == endpoint && controller.activeRoute?.endpoint == endpoint)
        #expect(controller.media.scope == nil && controller.media.pipeline == nil && !controller.foregroundResourcesReady)
        #expect(!controller.media.photoBackups.backgroundAutomaticEnabled && !controller.media.photoBackups.running)
        await controller.signOut(deleteLocalData: true)
        // 后台同意头由原备份store读取；只清除此唯一合成namespace的空恢复目录。
        try await SQLiteLibraryIndexStore().removeAccount(namespace: scope.cacheNamespace)
    }

    @Test(arguments: LibraryBackgroundSyncKind.allCases) @MainActor
    func backgroundExpirationPreventsLateSessionRestorationFromStartingSync(kind: LibraryBackgroundSyncKind) async throws {
        let sessions = SuspendedBackgroundSessionStore()
        let service = RouteRestoreService(reachableEndpoints: [])
        let controller = AppSessionController(
            transfers: nil,
            service: service, sessionStore: sessions,
            profileStore: ConnectionProfileStore(suiteName: "BackgroundSync-\(UUID().uuidString)"),
            networkMonitoringEnabled: false
        )
        controller.handleBackgroundTransition()
        let id = UUID()
        let work = Task { await controller.performBackgroundSync(id: id, kind: kind) }
        for _ in 0 ..< 150 {
            if await sessions.hasPendingLoad {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await sessions.hasPendingLoad)
        controller.endBackgroundSync(id: id)
        await sessions.completeLoad(with: .fixture)
        #expect(await work.value == false)
        #expect(await service.validatedEndpoints.isEmpty)
        #expect(controller.media.pipeline == nil)
        #expect(!controller.libraryIndex.hasActiveSyncWork)
        // A cancelled headless preparation must remain retryable in foreground.
        await controller.handleForegroundTransition()
        guard case .signedOut = controller.state else {
            Issue.record("Expected foreground startup to retry the cancelled restoration")
            return
        }
        #expect(await sessions.loadCount == 2)
    }

    @Test @MainActor func signOutWinsOverAnInFlightBackgroundCredentialRead() async throws {
        let sessions = SuspendedBackgroundSessionStore()
        let service = RouteRestoreService(reachableEndpoints: [])
        let controller = AppSessionController(
            transfers: nil,
            service: service, sessionStore: sessions,
            profileStore: ConnectionProfileStore(suiteName: "BackgroundSync-\(UUID().uuidString)"),
            networkMonitoringEnabled: false
        )
        controller.handleBackgroundTransition()
        let id = UUID()
        let work = Task { await controller.performBackgroundSync(id: id) }
        for _ in 0 ..< 150 {
            if await sessions.hasPendingLoad {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await sessions.hasPendingLoad)
        controller.endBackgroundSync(id: id)
        await controller.signOut()
        await sessions.completeLoad(with: .fixture)
        #expect(await work.value == false)
        guard case .signedOut = controller.state else {
            Issue.record("Stale credentials must not restore a signed-out account")
            return
        }
        #expect(await service.validatedEndpoints.isEmpty)
        #expect(!controller.libraryIndex.hasActiveSyncWork)
    }

    @Test @MainActor func concurrentStartupCallsShareOneCredentialRead() async throws {
        let sessions = SuspendedBackgroundSessionStore()
        let controller = AppSessionController(
            transfers: nil,
            sessionStore: sessions,
            profileStore: ConnectionProfileStore(suiteName: "BackgroundSync-\(UUID().uuidString)"),
            networkMonitoringEnabled: false
        )
        let first = Task { await controller.start() }
        let second = Task { await controller.start() }
        for _ in 0 ..< 150 {
            if await sessions.hasPendingLoad {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await sessions.hasPendingLoad)
        await sessions.completeLoad(with: nil)
        await first.value
        await second.value
        #expect(await sessions.loadCount == 1)
    }

    @Test func lazyMediaDataLoaderDoesNotConstructNetworkLoaderUntilNeeded() async {
        let factoryCount = LockedCounter()
        let underlying = CountingDataLoader()
        let loader = LazyMediaDataLoader {
            factoryCount.increment()
            return underlying
        }

        #expect(factoryCount.value == 0)

        await withCheckedContinuation { continuation in
            _ = loader.loadData(
                with: URLRequest(url: URL(string: "https://example.com/image.jpg")!),
                didReceiveData: { _, _ in },
                completion: { _ in continuation.resume() }
            )
        }

        #expect(factoryCount.value == 1)
        #expect(underlying.loadCount == 1)
    }

    @Test func defaultTimelineQueryKeepsStackMembersSeparate() {
        #expect(TimelineQuery().includesStacks == false)
    }

    @Test @MainActor func destinationOrderMatchesImmichNavigation() {
        let destinations = AppDestination.allCases
        let titles = destinations.map(\.title)

        #expect(destinations == [.photos, .albums, .library, .search])
        #expect(titles == ["Photos", "Albums", "Library", "Search"])
    }

    @Test @MainActor func fixtureIdentifiersAreUnique() {
        let assetIDs = PreviewFixtures.assets.map(\.id)
        let albumIDs = PreviewFixtures.albums.map(\.id)
        let collectionIDs = PreviewFixtures.collections.map(\.id)

        #expect(Set(assetIDs).count == assetIDs.count)
        #expect(Set(albumIDs).count == albumIDs.count)
        #expect(Set(collectionIDs).count == collectionIDs.count)
    }

    @Test @MainActor func fixtureLibraryCoversReadOnlyDestinations() {
        let hasPhotoSections = !PreviewFixtures.photoSections.isEmpty
        let hasSharedAlbum = PreviewFixtures.albums.contains { $0.isShared }
        let collectionKinds = Set(PreviewFixtures.collections.map(\.kind))

        #expect(hasPhotoSections)
        #expect(hasSharedAlbum)
        #expect(collectionKinds == Set(FixtureCollectionKind.allCases))
    }

    @Test func featureSourcesCannotImportImmichAPI() throws {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let features = repository.appending(path: "Remmich/Features", directoryHint: .isDirectory)
        let files = FileManager.default.enumerator(at: features, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" } ?? []

        for file in files {
            #expect(try String(contentsOf: file, encoding: .utf8).contains("import ImmichAPI") == false,
                    "Feature must not import ImmichAPI: \(file.path)")
        }
    }

    @Test func compatibilityAcceptsTestedMajorAndRejectsBreakingMajor() {
        let tested = ServerVersion(major: 3, minor: 2, patch: 0, prerelease: nil)
        let breaking = ServerVersion(major: 4, minor: 0, patch: 0, prerelease: nil)

        #expect(ServerCompatibility.rejectionMessage(for: tested) == nil)
        #expect(ServerCompatibility.rejectionMessage(for: breaking)?.contains("v4.0.0") == true)
    }

    @Test @MainActor func freshSignInUsesImplicitPrimaryWithoutSavingAProfile() async {
        let service = SequencedRouteService(validationResults: [])
        let sessionStore = MemorySessionStore(session: nil)
        let profileStore = ConnectionProfileStore(suiteName: "RemmichTests-\(UUID().uuidString)")
        let controller = AppSessionController(
            transfers: nil,
            service: service,
            sessionStore: sessionStore,
            profileStore: profileStore,
            networkMonitoringEnabled: false,
            pathChangeDebounce: .zero
        )
        await controller.start()

        await controller.signIn(
            email: "ender@example.com",
            password: "password",
            server: serverDetails
        )
        await controller.handleNetworkPathChange(usesWiFi: true)

        guard case let .signedIn(session) = controller.state else {
            Issue.record("Expected a signed-in session")
            return
        }
        #expect(session == .fixture)
        #expect(controller.activeRoute == ActiveConnectionRoute(kind: .primary, endpoint: session.apiURL))
        #expect(controller.routeStatus == .connected)
        #expect(controller.connectionProfile == ConnectionProfile())
        #expect(await profileStore.load(for: MediaAccountScope(session: .fixture)) == ConnectionProfile())
        #expect(await service.validateCallCount == 0)
        #expect(await service.activatedEndpoints.isEmpty)
    }

    @Test @MainActor func implicitPrimaryRevalidatesAfterInitialNetworkCallback() async {
        let service = SequencedRouteService(validationResults: [.reachable])
        let controller = AppSessionController(
            transfers: nil,
            service: service,
            sessionStore: MemorySessionStore(session: nil),
            profileStore: ConnectionProfileStore(suiteName: "RemmichTests-\(UUID().uuidString)"),
            networkMonitoringEnabled: false,
            pathChangeDebounce: .zero
        )
        await controller.start()
        await controller.signIn(email: "ender@example.com", password: "password", server: serverDetails)

        await controller.handleNetworkPathChange(usesWiFi: true)
        #expect(await service.validateCallCount == 0)

        await controller.handleNetworkPathChange(usesWiFi: true)
        #expect(await service.validateCallCount == 0)

        await controller.handleNetworkPathChange(usesWiFi: false)
        #expect(await service.validateCallCount == 1)
        #expect(controller.activeRoute == ActiveConnectionRoute(
            kind: .primary,
            endpoint: AccountSession.fixture.apiURL
        ))
        #expect(controller.routeStatus == .connected)
        #expect(await service.activatedEndpoints.isEmpty)
    }

    /// 原路径/路由链实际通知备份：首次快照、验证失败和后台均不交付；同endpoint恢复及前台重新验证交付新token。
    @Test(.timeLimit(.minutes(1))) @MainActor func verifiedNetworkPathsReachBackupOnlyInTheCurrentForegroundContext() async throws {
        let endpoint = try #require(URL(string: "https://backup-route-\(UUID().uuidString.lowercased()).invalid/api"))
        let session = checksumLookupSession(endpoint: endpoint, user: UUID().uuidString, token: "route-fixture")
        let scope = MediaAccountScope(session: session)
        let root = FileManager.default.temporaryDirectory.appending(path: "BackupRoute-\(UUID())", directoryHint: .isDirectory)
        let suite = "BackupRoute-\(UUID())"
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let source = ImmichTimelineRepository(readLoader: { request, _ in
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"]))
            return (Data("[]".utf8), response)
        })
        let service = RouteRestoreService(reachableEndpoints: [endpoint])
        let controller = AppSessionController(transfers: nil, service: service, sessionStore: MemorySessionStore(session: session),
                                              profileStore: ConnectionProfileStore(suiteName: suite),
                                              libraryIndexStore: .init(databaseURL: root.appending(path: "index.sqlite")), libraryIndexPreferences: preferences,
                                              networkMonitoringEnabled: false, pathChangeDebounce: .zero, timeline: source)
        do {
            await controller.start()
            let backup = controller.media.photoBackups
            await backup.automaticConditionsChanged(using: controller.media.management, scope: controller.media.scope, active: true)?.value
            await controller.handleNetworkPathChange(usesWiFi: true)
            #expect(backup.lastValidatedNetworkRecoveryEvent == nil)
            await service.setReachableEndpoints([])
            await controller.handleNetworkPathChange(usesWiFi: false, isSatisfied: false)
            #expect(controller.routeStatus == .unavailable && backup.lastValidatedNetworkRecoveryEvent == nil)
            await service.setReachableEndpoints([endpoint])
            await controller.handleNetworkPathChange(usesWiFi: true)
            let first = try #require(backup.lastValidatedNetworkRecoveryEvent)
            #expect(controller.routeStatus == .connected && controller.activeRoute?.endpoint == endpoint)
            let validations = await service.validatedEndpoints.count
            await controller.handleNetworkPathChange(usesWiFi: true)
            #expect(backup.lastValidatedNetworkRecoveryEvent == first)
            #expect(await service.validatedEndpoints.count == validations)
            controller.handleBackgroundTransition()
            await controller.handleNetworkPathChange(usesWiFi: false)
            #expect(backup.lastValidatedNetworkRecoveryEvent == first)
            await controller.handleForegroundTransition()
            await backup.automaticConditionsChanged(using: controller.media.management, scope: controller.media.scope, active: true)?.value
            #expect(backup.lastValidatedNetworkRecoveryEvent != nil && backup.lastValidatedNetworkRecoveryEvent != first)
            #expect(!backup.foregroundAutomaticEnabled && !backup.running)
        } catch {
            await controller.signOut(deleteLocalData: true)
            await controller.media.photoBackups.automaticConditionsChanged(using: controller.media.management, scope: nil, active: false)?.value
            try? await SQLiteLibraryIndexStore().removeAccount(namespace: scope.cacheNamespace)
            throw error
        }
        await controller.signOut(deleteLocalData: true)
        await controller.media.photoBackups.automaticConditionsChanged(using: controller.media.management, scope: nil, active: false)?.value
        try await SQLiteLibraryIndexStore().removeAccount(namespace: scope.cacheNamespace)
    }

    @Test @MainActor func rapidPathChangeBurstDebouncesToOneEvaluation() async {
        let service = SequencedRouteService(validationResults: [])
        let controller = AppSessionController(
            transfers: nil,
            service: service,
            sessionStore: MemorySessionStore(session: nil),
            profileStore: ConnectionProfileStore(suiteName: "RemmichTests-\(UUID().uuidString)"),
            networkMonitoringEnabled: false,
            pathChangeDebounce: .milliseconds(50)
        )
        await controller.start()
        await controller.signIn(email: "ender@example.com", password: "password", server: serverDetails)
        await controller.handleNetworkPathChange(usesWiFi: true)

        // A real interface transition (Wi-Fi associating, a VPN/proxy tunnel re-establishing)
        // fires a burst of raw path callbacks, not one clean event. Without debouncing,
        // cancel-and-replace only guarantees a stale evaluation can't win — it does not
        // guarantee any evaluation survives long enough to finish if callbacks keep arriving
        // faster than one round trip, which can livelock the selector indefinitely. The burst
        // below must collapse into exactly one evaluation of the settled state.
        await withTaskGroup(of: Void.self) { group in
            for usesWiFi in [false, true, false, true, false, true, false] {
                group.addTask { await controller.handleNetworkPathChange(usesWiFi: usesWiFi) }
            }
        }

        #expect(controller.routeStatus == .connected)
        #expect(controller.activeRoute == ActiveConnectionRoute(
            kind: .primary,
            endpoint: AccountSession.fixture.apiURL
        ))
        #expect(await service.validateCallCount == 1)
    }

    @Test @MainActor func staleRouteEvaluationIsSupersededNotQueuedBehindIt() async {
        let service = SequentiallyStuckValidationService()
        let controller = AppSessionController(
            transfers: nil,
            service: service,
            sessionStore: MemorySessionStore(session: nil),
            profileStore: ConnectionProfileStore(suiteName: "RemmichTests-\(UUID().uuidString)"),
            networkMonitoringEnabled: false,
            pathChangeDebounce: .zero
        )
        await controller.start()
        await controller.signIn(email: "ender@example.com", password: "password", server: serverDetails)
        await controller.handleNetworkPathChange(usesWiFi: true)

        let stuck = Task { await controller.handleNetworkPathChange(usesWiFi: false) }
        await service.waitUntilFirstValidationStarts()

        // A later trigger must run its own evaluation to a terminal state rather than wait
        // behind the still-suspended first one — this is the difference between cancelling
        // a stale evaluation and merely queueing a rerun after it eventually finishes.
        await controller.handleNetworkPathChange(usesWiFi: true)

        #expect(controller.routeStatus == .connected)
        #expect(controller.activeRoute == ActiveConnectionRoute(
            kind: .primary,
            endpoint: AccountSession.fixture.apiURL
        ))

        // Resuming the abandoned first validation must not clobber the settled state above,
        // since its evaluation generation was superseded before it ever returned.
        await service.resumeFirstValidation()
        await stuck.value
        #expect(controller.routeStatus == .connected)
    }

    @Test @MainActor func signOutCancelsSuspendedRouteEvaluation() async {
        let service = SuspendedValidationService()
        let sessionStore = MemorySessionStore(session: nil)
        let controller = AppSessionController(
            transfers: nil,
            service: service,
            sessionStore: sessionStore,
            profileStore: ConnectionProfileStore(suiteName: "RemmichTests-\(UUID().uuidString)"),
            networkMonitoringEnabled: false,
            pathChangeDebounce: .zero
        )
        await controller.start()
        await controller.signIn(email: "ender@example.com", password: "password", server: serverDetails)
        await controller.handleNetworkPathChange(usesWiFi: true)

        let evaluation = Task { await controller.handleNetworkPathChange(usesWiFi: false) }
        await service.waitUntilValidationStarts()
        await controller.signOut()
        await service.resumeValidation(with: .reachable)
        await evaluation.value

        guard case .signedOut = controller.state else {
            Issue.record("Expected sign-out to win over the suspended route evaluation")
            return
        }
        #expect(controller.activeRoute == nil)
        #expect(controller.routeStatus == .waitingForNetwork)
        #expect(await sessionStore.storedSession() == nil)
    }

    @Test @MainActor func rejectedImplicitPrimarySessionReturnsToOnboarding() async {
        let rejected = RouteValidationResult.failed(
            message: "The saved session is not authorized.",
            kind: .sessionRejected
        )
        let sessionStore = MemorySessionStore(session: AccountSession.fixture)
        let controller = AppSessionController(
            transfers: nil,
            service: SequencedRouteService(validationResults: [rejected]),
            sessionStore: sessionStore,
            profileStore: ConnectionProfileStore(suiteName: "RemmichTests-\(UUID().uuidString)"),
            networkMonitoringEnabled: false,
            pathChangeDebounce: .zero
        )

        await controller.start()

        guard case .signedOut = controller.state else {
            Issue.record("Expected a revoked saved session to return to onboarding")
            return
        }
        #expect(controller.activeRoute == nil)
        #expect(await sessionStore.storedSession() == nil)
    }

    @Test @MainActor func transientImplicitPrimaryFailureRetainsSavedSession() async {
        let transient = RouteValidationResult.failed(
            message: "The endpoint could not be reached.",
            kind: .transient
        )
        let sessionStore = MemorySessionStore(session: AccountSession.fixture)
        let controller = AppSessionController(
            transfers: nil,
            service: SequencedRouteService(validationResults: [transient]),
            sessionStore: sessionStore,
            profileStore: ConnectionProfileStore(suiteName: "RemmichTests-\(UUID().uuidString)"),
            networkMonitoringEnabled: false,
            pathChangeDebounce: .zero
        )

        await controller.start()

        guard case .signedIn = controller.state else {
            Issue.record("Expected a transient outage to retain the saved session")
            return
        }
        #expect(controller.activeRoute == nil)
        #expect(controller.routeStatus == .waitingForNetwork)
        #expect(await sessionStore.storedSession() == AccountSession.fixture)
    }

    @Test @MainActor func firstNetworkCallbackTriggersEvaluationWhenRouteIsUnresolved() async {
        let transient = RouteValidationResult.failed(
            message: "The endpoint could not be reached.",
            kind: .transient
        )
        let service = SequencedRouteService(validationResults: [transient])
        let sessionStore = MemorySessionStore(session: AccountSession.fixture)
        let controller = AppSessionController(
            transfers: nil,
            service: service,
            sessionStore: sessionStore,
            profileStore: ConnectionProfileStore(suiteName: "RemmichTests-\(UUID().uuidString)"),
            networkMonitoringEnabled: false,
            pathChangeDebounce: .zero
        )

        await controller.start()
        #expect(controller.routeStatus == .waitingForNetwork)
        #expect(await service.validateCallCount == 1)

        // The very first network-path callback must not be discarded as redundant noise while
        // the route is still unresolved — unlike the already-connected case, there is nothing
        // to protect here, and it may be the only signal the app gets before the next path
        // change or foreground activation.
        await controller.handleNetworkPathChange(usesWiFi: true)

        #expect(controller.routeStatus == .connected)
        #expect(controller.activeRoute == ActiveConnectionRoute(
            kind: .primary,
            endpoint: AccountSession.fixture.apiURL
        ))
        #expect(await service.validateCallCount == 2)
    }

    @Test @MainActor func allConfiguredRoutesRejectingSessionReturnsToOnboarding() async throws {
        let rejected = RouteValidationResult.failed(
            message: "The saved session is not authorized.",
            kind: .sessionRejected
        )
        let sessionStore = MemorySessionStore(session: AccountSession.fixture)
        let profileStore = ConnectionProfileStore(suiteName: "RemmichTests-\(UUID().uuidString)")
        try await profileStore.save(ConnectionProfile(fallbackEndpoints: [
            url("https://one.example/api"),
            url("https://two.example/api"),
        ]), for: MediaAccountScope(session: .fixture))
        let controller = AppSessionController(
            transfers: nil,
            service: SequencedRouteService(validationResults: [rejected, rejected]),
            sessionStore: sessionStore,
            profileStore: profileStore,
            networkMonitoringEnabled: false,
            pathChangeDebounce: .zero
        )

        await controller.start()

        guard case .signedOut = controller.state else {
            Issue.record("Expected every route rejecting the token to return to onboarding")
            return
        }
        #expect(await sessionStore.storedSession() == nil)
    }

    @Test @MainActor func corruptSavedSessionIsDeletedAndReturnsToOnboarding() async {
        let sessionStore = MemorySessionStore(session: nil, loadError: .corruptPayload)
        let controller = AppSessionController(
            transfers: nil,
            service: RestoreService(),
            sessionStore: sessionStore,
            profileStore: ConnectionProfileStore(suiteName: "RemmichTests-\(UUID().uuidString)"),
            networkMonitoringEnabled: false,
            pathChangeDebounce: .zero
        )

        await controller.start()

        guard case .signedOut = controller.state else {
            Issue.record("Expected a corrupt saved session to return to onboarding")
            return
        }
        #expect(await sessionStore.deleteCallCount == 1)
    }

    @Test @MainActor func unavailableKeychainIsNotDeleted() async {
        let sessionStore = MemorySessionStore(
            session: nil,
            loadError: .unavailable(message: "Keychain is temporarily unavailable.")
        )
        let controller = AppSessionController(
            transfers: nil,
            service: RestoreService(),
            sessionStore: sessionStore,
            profileStore: ConnectionProfileStore(suiteName: "RemmichTests-\(UUID().uuidString)"),
            networkMonitoringEnabled: false,
            pathChangeDebounce: .zero
        )

        await controller.start()

        guard case let .failed(message, server) = controller.state else {
            Issue.record("Expected a temporary Keychain error to remain recoverable")
            return
        }
        #expect(message == "Keychain is temporarily unavailable.")
        #expect(server == nil)
        #expect(await sessionStore.deleteCallCount == 0)
    }

    @Test @MainActor func profileSaveUsesCanonicalSharedEndpointNormalization() async throws {
        let service = SequencedRouteService(validationResults: [.reachable, .reachable])
        let profileStore = ConnectionProfileStore(suiteName: "RemmichTests-\(UUID().uuidString)")
        let controller = AppSessionController(
            transfers: nil,
            service: service,
            sessionStore: MemorySessionStore(session: nil),
            profileStore: profileStore,
            networkMonitoringEnabled: false,
            pathChangeDebounce: .zero
        )
        await controller.start()
        await controller.signIn(email: "ender@example.com", password: "password", server: serverDetails)
        let expected = try ConnectionProfile(
            primaryEndpoint: url("http://immich.local:2283/api"),
            fallbackEndpoints: [url("https://ender-nas.example:2283/api")]
        )

        let result = await controller.saveConnectionProfile(ConnectionProfileDraft(
            primaryAddress: "http://immich.local:2283",
            fallbackAddresses: ["ender-nas.example:2283"]
        ))

        #expect(result == .saved(profile: expected))
        #expect(controller.connectionProfile == expected)
        #expect(await profileStore.load(for: MediaAccountScope(session: .fixture)) == expected)
        #expect(try controller.activeRoute == ActiveConnectionRoute(
            kind: .primary,
            endpoint: #require(expected.primaryEndpoint)
        ))
        #expect(controller.routeStatus == .connected)
        #expect(await service.validateCallCount == 2)
        #expect(try await service.activatedEndpoints == [#require(expected.primaryEndpoint)])
    }

    @Test @MainActor func profileSaveRevalidatesMatchingImplicitPrimaryEndpoint() async {
        let service = SequencedRouteService(validationResults: [.reachable])
        let profileStore = ConnectionProfileStore(suiteName: "RemmichTests-\(UUID().uuidString)")
        let controller = AppSessionController(
            transfers: nil,
            service: service,
            sessionStore: MemorySessionStore(session: nil),
            profileStore: profileStore,
            networkMonitoringEnabled: false,
            pathChangeDebounce: .zero
        )
        await controller.start()
        await controller.signIn(email: "ender@example.com", password: "password", server: serverDetails)
        let endpoint = AccountSession.fixture.apiURL
        let profile = ConnectionProfile(primaryEndpoint: endpoint)

        let result = await controller.saveConnectionProfile(ConnectionProfileDraft(
            primaryAddress: endpoint.absoluteString
        ))

        #expect(result == .saved(profile: profile))
        #expect(controller.connectionProfile == profile)
        #expect(controller.activeRoute == ActiveConnectionRoute(kind: .primary, endpoint: endpoint))
        #expect(controller.routeStatus == .connected)
        #expect(await service.validateCallCount == 1)
        #expect(await service.activatedEndpoints.isEmpty)
    }

    @Test @MainActor func profileSavePersistsUnavailableExternalEndpointAndReportsFailure() async throws {
        let failure = RouteValidationResult.failed(
            message: "The endpoint is unavailable on this path.",
            kind: .endpointRejected
        )
        let service = SequencedRouteService(validationResults: [failure])
        let profileStore = ConnectionProfileStore(suiteName: "RemmichTests-\(UUID().uuidString)")
        let controller = AppSessionController(
            transfers: nil,
            service: service,
            sessionStore: MemorySessionStore(session: nil),
            profileStore: profileStore,
            networkMonitoringEnabled: false,
            pathChangeDebounce: .zero
        )
        await controller.start()
        await controller.signIn(email: "ender@example.com", password: "password", server: serverDetails)
        let endpoint = try url("https://wrong-account.example/api")

        let result = await controller.saveConnectionProfile(ConnectionProfileDraft(
            fallbackAddresses: [endpoint.absoluteString]
        ))

        #expect(result == .saved(profile: ConnectionProfile(fallbackEndpoints: [endpoint])))
        #expect(await profileStore.load(for: MediaAccountScope(session: .fixture)) == ConnectionProfile(fallbackEndpoints: [endpoint]))
        #expect(controller.activeRoute == ActiveConnectionRoute(
            kind: .primary,
            endpoint: AccountSession.fixture.apiURL
        ))
        #expect(controller.routeStatus == .waitingForNetwork)
        #expect(await service.validateCallCount == 1)
        #expect(await service.activatedEndpoints.isEmpty)
    }

    @Test @MainActor func profileSaveRevalidatesRetainedRouteBeforeRestoringConnectedStatus() async throws {
        let session = AccountSession.fixture
        let endpoint = session.apiURL
        let profile = ConnectionProfile(fallbackEndpoints: [endpoint])
        let service = RouteRestoreService(reachableEndpoints: [endpoint])
        let profileStore = ConnectionProfileStore(suiteName: "RemmichTests-\(UUID().uuidString)")
        try await profileStore.save(profile, for: MediaAccountScope(session: .fixture))
        let controller = AppSessionController(
            transfers: nil,
            service: service,
            sessionStore: MemorySessionStore(session: session),
            profileStore: profileStore,
            networkMonitoringEnabled: false,
            pathChangeDebounce: .zero
        )
        await controller.start()
        #expect(controller.activeRoute == ActiveConnectionRoute(kind: .fallback, endpoint: endpoint))
        #expect(controller.routeStatus == .connected)

        await service.setReachableEndpoints([])
        await controller.handleNetworkPathChange(usesWiFi: true)
        await controller.handleNetworkPathChange(usesWiFi: false)
        #expect(controller.activeRoute == ActiveConnectionRoute(kind: .fallback, endpoint: endpoint))
        #expect(controller.routeStatus == .unavailable)

        await service.setReachableEndpoints([endpoint])
        await service.resetValidatedEndpoints()
        let result = await controller.saveConnectionProfile(ConnectionProfileDraft(
            fallbackAddresses: [endpoint.absoluteString]
        ))

        #expect(result == .saved(profile: profile))
        #expect(controller.activeRoute == ActiveConnectionRoute(kind: .fallback, endpoint: endpoint))
        #expect(controller.routeStatus == .connected)
        #expect(await service.validatedEndpoints == [endpoint])
    }

    @Test @MainActor func savedSessionRestoresSignedInState() async {
        let session = AccountSession.fixture
        let controller = AppSessionController(
            transfers: nil,
            service: RestoreService(),
            sessionStore: MemorySessionStore(session: session),
            profileStore: ConnectionProfileStore(suiteName: "RemmichTests-\(UUID().uuidString)"),
            networkMonitoringEnabled: false,
            pathChangeDebounce: .zero
        )

        await controller.start()

        guard case let .signedIn(restored) = controller.state else {
            Issue.record("Expected a restored signed-in session")
            return
        }
        #expect(restored == session)
        #expect(controller.activeRoute?.endpoint == session.apiURL)
        #expect(controller.routeStatus == .connected)
    }

    @Test @MainActor func restoredSessionServesCacheOnlyThumbnailsWhileValidatingRoute() async {
        let service = SuspendedValidationService()
        let controller = AppSessionController(
            transfers: nil,
            service: service,
            sessionStore: MemorySessionStore(session: .fixture),
            profileStore: ConnectionProfileStore(suiteName: "RemmichTests-\(UUID().uuidString)"),
            networkMonitoringEnabled: false,
            pathChangeDebounce: .zero
        )
        let descriptor = MediaRequestDescriptor(
            assetID: "asset-1",
            updatedAt: .now,
            derivative: .thumbnail,
            targetPixels: .init(width: 300, height: 200)
        )

        let restoration = Task { await controller.start() }
        await service.waitUntilValidationStarts()

        for _ in 0 ..< 500 {
            if controller.foregroundResourcesReady {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }

        #expect(controller.foregroundResourcesReady)
        #expect(controller.media.activeAPIURL == nil)
        #expect(controller.locations.mapEndpoint == nil)
        #expect(controller.media.imageRequest(for: descriptor)?.options.contains(.returnCacheDataDontLoad) == true)
        await #expect(throws: TimelineReadError.routeUnavailable) {
            try await controller.timeline.bucketSummaries(query: .init())
        }

        await service.resumeValidation(with: .reachable)
        await restoration.value

        #expect(controller.media.activeAPIURL == AccountSession.fixture.apiURL)
        #expect(controller.locations.mapEndpoint == AccountSession.fixture.apiURL)
        #expect(controller.media.imageRequest(for: descriptor)?.options.contains(.returnCacheDataDontLoad) == false)
    }

    @Test @MainActor func signOutDuringParallelRestorationRejectsLateValidation() async {
        let service = SuspendedValidationService()
        let fixture = AccountSession.fixture
        let session = AccountSession(apiURL: fixture.apiURL, accessToken: fixture.accessToken,
                                     userID: "startup-\(UUID().uuidString)", userEmail: fixture.userEmail,
                                     name: fixture.name, isAdmin: fixture.isAdmin, serverVersion: fixture.serverVersion)
        let controller = AppSessionController(
            transfers: nil, service: service, sessionStore: MemorySessionStore(session: session),
            profileStore: ConnectionProfileStore(suiteName: "RemmichTests-\(UUID().uuidString)"),
            networkMonitoringEnabled: false, pathChangeDebounce: .zero
        )
        let restoration = Task { await controller.start() }
        await service.waitUntilValidationStarts()
        await controller.signOut()
        await service.resumeValidation(with: .reachable)
        await restoration.value
        guard case .signedOut = controller.state else {
            Issue.record("Late startup validation restored a signed-out account")
            return
        }
        #expect(controller.activeRoute == nil)
        #expect(!controller.foregroundResourcesReady)
        #expect(controller.media.pipeline == nil)
        #expect(controller.locations.mapEndpoint == nil)
    }

    @Test @MainActor func savedSessionRestorationIgnoresDuplicateInitialLifecycleTriggers() async {
        let service = SuspendedValidationService()
        let controller = AppSessionController(
            transfers: nil,
            service: service,
            sessionStore: MemorySessionStore(session: .fixture),
            profileStore: ConnectionProfileStore(suiteName: "RemmichTests-\(UUID().uuidString)"),
            networkMonitoringEnabled: false,
            pathChangeDebounce: .zero
        )

        let restoration = Task { await controller.start() }
        await service.waitUntilValidationStarts()

        var foregroundEntered = false
        let foreground = Task {
            foregroundEntered = true
            await controller.handleForegroundTransition()
        }
        for _ in 0 ..< 150 {
            if foregroundEntered {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(foregroundEntered)
        await controller.handleNetworkPathChange(usesWiFi: true)

        #expect(await service.validateCallCount == 1)

        await service.resumeValidation(with: .reachable)
        await restoration.value
        await foreground.value

        #expect(controller.routeStatus == .connected)
        #expect(await service.validateCallCount == 1)
    }

    @Test @MainActor func savedSessionRestoresThroughLocalRouteWhenLoginEndpointIsUnavailable() async throws {
        let session = AccountSession.fixture
        let sessionStore = MemorySessionStore(session: session)
        let profileStore = ConnectionProfileStore(suiteName: "RemmichTests-\(UUID().uuidString)")
        let local = try url("http://immich.local/api")
        try await profileStore.save(ConnectionProfile(
            primaryEndpoint: local,
            fallbackEndpoints: [session.apiURL]
        ), for: MediaAccountScope(session: .fixture))
        let service = RouteRestoreService(reachableEndpoints: [local])
        let controller = AppSessionController(
            transfers: nil,
            service: service,
            sessionStore: sessionStore,
            profileStore: profileStore,
            networkMonitoringEnabled: false,
            pathChangeDebounce: .zero
        )

        await controller.start()

        guard case let .signedIn(restored) = controller.state else {
            Issue.record("Expected the saved identity to survive an unavailable login endpoint")
            return
        }
        #expect(restored == session)
        #expect(controller.activeRoute == ActiveConnectionRoute(kind: .primary, endpoint: local))
        #expect(controller.media.activeAPIURL == local)
        #expect(controller.routeStatus == .connected)
        #expect(await service.restoreCallCount == 0)
        #expect(await sessionStore.storedSession() == session)
    }

    @Test @MainActor func personalTeamRestoreTriesLocalWithoutWaitingForAPathUpdate() async throws {
        let session = AccountSession.fixture
        let sessionStore = MemorySessionStore(session: session)
        let profileStore = ConnectionProfileStore(suiteName: "RemmichTests-\(UUID().uuidString)")
        let local = try url("http://immich.local/api")
        try await profileStore.save(ConnectionProfile(
            primaryEndpoint: local,
            fallbackEndpoints: [session.apiURL]
        ), for: MediaAccountScope(session: .fixture))
        let service = RouteRestoreService(reachableEndpoints: [local])
        let controller = AppSessionController(
            transfers: nil,
            service: service,
            sessionStore: sessionStore,
            profileStore: profileStore,
            networkMonitoringEnabled: false,
            pathChangeDebounce: .zero
        )

        await controller.start()
        #expect(controller.activeRoute == ActiveConnectionRoute(kind: .primary, endpoint: local))
        #expect(controller.media.activeAPIURL == local)
        #expect(controller.routeStatus == .connected)
        #expect(await sessionStore.storedSession() == session)
    }

    @Test @MainActor func pathChangeSwitchesFromLocalToExternalEndpoint() async throws {
        let session = AccountSession.fixture
        let profileStore = ConnectionProfileStore(suiteName: "RemmichTests-\(UUID().uuidString)")
        let local = try url("http://immich.local/api")
        let external = try url("https://tailnet.example/api")
        try await profileStore.save(ConnectionProfile(
            primaryEndpoint: local,
            fallbackEndpoints: [external]
        ), for: MediaAccountScope(session: .fixture))
        let service = RouteRestoreService(reachableEndpoints: [local, external])
        let controller = AppSessionController(
            transfers: nil,
            service: service,
            sessionStore: MemorySessionStore(session: session),
            profileStore: profileStore,
            networkMonitoringEnabled: false,
            pathChangeDebounce: .zero
        )

        await controller.start()
        #expect(controller.activeRoute == ActiveConnectionRoute(kind: .primary, endpoint: local))

        await controller.handleNetworkPathChange(usesWiFi: true)
        await service.resetValidatedEndpoints()
        await service.setReachableEndpoints([external])
        await controller.handleNetworkPathChange(usesWiFi: false)

        #expect(controller.activeRoute == ActiveConnectionRoute(kind: .fallback, endpoint: external))
        #expect(controller.media.activeAPIURL == external)
        #expect(controller.routeStatus == .connected)
        #expect(await service.validatedEndpoints == [local, external])
    }

    @Test @MainActor func connectionProfileStoresUnreachableCandidateWithoutDroppingActiveRoute() async throws {
        let session = AccountSession.fixture
        let profileStore = ConnectionProfileStore(suiteName: "RemmichTests-\(UUID().uuidString)")
        let unreachable = try url("http://offline.local/api")
        let controller = AppSessionController(
            transfers: nil,
            service: RouteRestoreService(reachableEndpoints: [session.apiURL]),
            sessionStore: MemorySessionStore(session: session),
            profileStore: profileStore,
            networkMonitoringEnabled: false,
            pathChangeDebounce: .zero
        )
        await controller.start()

        let result = await controller.saveConnectionProfile(ConnectionProfileDraft(
            primaryAddress: unreachable.absoluteString,
            fallbackAddresses: [session.apiURL.absoluteString]
        ))

        let expected = ConnectionProfile(
            primaryEndpoint: unreachable,
            fallbackEndpoints: [session.apiURL]
        )
        #expect(result == .saved(profile: expected))
        #expect(controller.connectionProfile == expected)
        #expect(await profileStore.load(for: MediaAccountScope(session: .fixture)) == expected)
        #expect(controller.activeRoute == ActiveConnectionRoute(kind: .fallback, endpoint: session.apiURL))
    }

    @Test @MainActor func newerVisibleBucketRefreshSupersedesDelayedMembershipChange() async {
        let reader = RefreshSupersessionTimelineReader()
        let store = PhotosTimelineStore(reader: reader)
        let bucketID = TimelineBucketID(rawValue: "2026-09-01T00:00:00.000Z")

        await store.load()
        let initialRevision = store.sectionsByID[bucketID]?.contentRevision
        #expect(store.sectionsByID[bucketID]?.assets.map(\.id) == ["original"])

        let delayed = Task { await store.loadBucket(bucketID, force: true) }
        await reader.waitUntilDelayedRefreshStarts()
        let replacement = Task { await store.loadBucket(bucketID, force: true) }
        await replacement.value

        #expect(store.sectionsByID[bucketID]?.assets.map(\.id) == ["replacement", "inserted"])
        let winningRevision = store.sectionsByID[bucketID]?.contentRevision
        #expect(winningRevision != initialRevision)

        await reader.resumeDelayedRefresh()
        await delayed.value

        #expect(store.sectionsByID[bucketID]?.assets.map(\.id) == ["replacement", "inserted"])
        #expect(store.sectionsByID[bucketID]?.contentRevision == winningRevision)
    }

    @Test @MainActor func mediaIdentitySurvivesRouteSwitchAndExcludesCredential() throws {
        let media = MediaLibraryController()
        try media.configure(session: .fixture, activeEndpoint: url("http://immich.local/api"))
        let descriptor = MediaRequestDescriptor(
            assetID: "asset-1",
            updatedAt: Date(timeIntervalSince1970: 1000),
            derivative: .thumbnail,
            targetPixels: .init(width: 400, height: 300)
        )
        let local = try #require(media.imageRequest(for: descriptor))

        try media.updateRoute(url("https://photos.example.com/api"))
        let external = try #require(media.imageRequest(for: descriptor))

        #expect(local.imageID == external.imageID)
        #expect(local.url != external.url)
        #expect(local.imageID?.contains(AccountSession.fixture.accessToken) == false)
        #expect(local.urlRequest?.value(forHTTPHeaderField: "Authorization") == "Bearer ui-test-token")
    }

    /// 缺失本机缓存回退到已编辑展示缩略图；精确检查两个参数，不能退回旧未编辑响应。
    @Test @MainActor func missingIndexedThumbnailFallsBackToActiveRoute() throws {
        let media = MediaLibraryController()
        let endpoint = try url("http://immich.local/api")
        media.configure(session: .fixture, activeEndpoint: endpoint)
        let revision = Date(timeIntervalSince1970: 1000)
        let missingURL = FileManager.default.temporaryDirectory
            .appending(path: "missing-\(UUID().uuidString).jpeg")
        media.registerWarmedThumbnails([
            .init(
                assetID: "missing-local-asset",
                sourceRevision: revision.ISO8601Format(),
                fileURL: missingURL
            ),
        ])
        let descriptor = MediaRequestDescriptor(
            assetID: "missing-local-asset",
            updatedAt: revision,
            derivative: .thumbnail,
            targetPixels: .init(width: 400, height: 300)
        )

        let request = try #require(media.imageRequest(for: descriptor))

        #expect(request.url?.path == "/api/assets/missing-local-asset/thumbnail")
        let query = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
        #expect(query.count == 2)
        #expect(query.first { $0.name == "size" }?.value == "thumbnail")
        #expect(query.first { $0.name == "edited" }?.value == "true")
        #expect(request.urlRequest?.value(forHTTPHeaderField: "Authorization") == "Bearer ui-test-token")
    }

    @Test @MainActor func warmedThumbnailUsesManagedFileAndDecodedMemoryCacheOnly() throws {
        let media = MediaLibraryController()
        try media.configure(session: .fixture, activeEndpoint: url("http://immich.local/api"))
        let revision = Date(timeIntervalSince1970: 1000)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let localURL = directory.appending(path: LibraryThumbnailCache.displayThumbnailFilename(assetID: "warmed-local-asset", updatedAt: revision))
        try Data([0xFF, 0xD8, 0xFF, 0xD9]).write(to: localURL)
        defer { try? FileManager.default.removeItem(at: directory) }
        media.registerWarmedThumbnails([
            .init(
                assetID: "warmed-local-asset",
                sourceRevision: revision.ISO8601Format(),
                fileURL: localURL
            ),
        ])
        let descriptor = MediaRequestDescriptor(
            assetID: "warmed-local-asset",
            updatedAt: revision,
            derivative: .thumbnail,
            targetPixels: .init(width: 400, height: 300)
        )

        let request = try #require(media.imageRequest(for: descriptor))

        #expect(request.url == nil)
        #expect(request.options.contains(.disableDiskCacheReads))
        #expect(request.options.contains(.disableDiskCacheWrites))
        #expect(!request.options.contains(.disableMemoryCacheReads))
        #expect(!request.options.contains(.disableMemoryCacheWrites))
    }

    @Test func mediaIdentityPartitionsAccountsAndDerivatives() {
        let first = AccountSession.fixture
        let second = AccountSession(
            apiURL: first.apiURL,
            accessToken: "other-token",
            userID: "other-user",
            userEmail: "other@example.com",
            name: "Other",
            isAdmin: false,
            serverVersion: first.serverVersion
        )
        let descriptor = MediaRequestDescriptor(
            assetID: "asset-1",
            updatedAt: Date(timeIntervalSince1970: 1000),
            derivative: .thumbnail,
            targetPixels: .init(width: 400, height: 300)
        )
        let preview = MediaRequestDescriptor(
            assetID: descriptor.assetID,
            updatedAt: descriptor.updatedAt,
            derivative: .preview,
            targetPixels: descriptor.targetPixels
        )

        #expect(descriptor.cacheKey(in: .init(session: first)) != descriptor.cacheKey(in: .init(session: second)))
        #expect(descriptor.cacheKey(in: .init(session: first)) != preview.cacheKey(in: .init(session: first)))
    }

    @Test func viewerPreviewUsesOneSizedIdentityForNeighborPrefetch() {
        let asset = Self.timelineAsset(id: "viewer-asset")
        let targetPixels = MediaPixelSize(width: 1206, height: 2622)
        let prefetch = MediaLibraryController.viewerPreviewDescriptor(
            for: asset,
            targetPixels: targetPixels
        )
        let display = MediaLibraryController.viewerPreviewDescriptor(
            for: asset,
            targetPixels: targetPixels
        )

        #expect(prefetch == display)
        #expect(display.derivative == .preview)
        #expect(display.targetPixels == targetPixels)
    }

    /// 查看器预览保留目标像素和preview规格，同时明确请求服务端已编辑版本。
    @Test @MainActor func viewerPreviewUsesTheSizedPreviewDerivative() throws {
        let media = MediaLibraryController()
        media.configure(session: .fixture, activeEndpoint: AccountSession.fixture.apiURL)
        let asset = Self.timelineAsset(id: "viewer-preview-asset")
        let targetPixels = MediaPixelSize(width: 1206, height: 2622)
        let descriptor = MediaLibraryController.viewerPreviewDescriptor(
            for: asset,
            targetPixels: targetPixels
        )
        let request = try #require(media.imageRequest(for: descriptor))

        #expect(descriptor.assetID == asset.id)
        #expect(descriptor.derivative == .preview)
        #expect(descriptor.targetPixels == targetPixels)
        #expect(request.url?.path == "/api/assets/viewer-preview-asset/thumbnail")
        let query = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
        #expect(query.count == 2)
        #expect(query.first { $0.name == "size" }?.value == "preview")
        #expect(query.first { $0.name == "edited" }?.value == "true")
    }

    @Test func fullSizeRedirectKeepsAuthorizationOnTheImmichOrigin() throws {
        var original = try URLRequest(url: url(
            "https://photos.example.com/api/assets/asset-1/thumbnail?size=fullsize"
        ))
        original.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        let proposed = try URLRequest(url: url(
            "https://photos.example.com/api/assets/asset-1/original"
        ))

        let redirected = MediaRedirectAuthorizationDelegate.redirectRequest(
            originalRequest: original,
            proposedRequest: proposed
        )

        #expect(redirected.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
    }

    @Test func fullSizeRedirectNeverLeaksAuthorizationToAnotherOrigin() throws {
        var original = try URLRequest(url: url(
            "https://photos.example.com/api/assets/asset-1/thumbnail?size=fullsize"
        ))
        original.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
        let proposed = try URLRequest(url: url(
            "https://cdn.example.com/api/assets/asset-1/original"
        ))

        let redirected = MediaRedirectAuthorizationDelegate.redirectRequest(
            originalRequest: original,
            proposedRequest: proposed
        )

        #expect(redirected.value(forHTTPHeaderField: "Authorization") == nil)
    }

    @Test @MainActor func viewerOriginalUsesTheOriginalDownloadEndpoint() throws {
        let media = MediaLibraryController()
        media.configure(session: .fixture, activeEndpoint: AccountSession.fixture.apiURL)
        let asset = Self.timelineAsset(id: "viewer-full-asset")
        let descriptor = MediaLibraryController.viewerOriginalDescriptor(for: asset)
        let request = try #require(media.imageRequest(for: descriptor))

        #expect(descriptor.assetID == asset.id)
        #expect(descriptor.derivative == .original)
        #expect(descriptor.targetPixels == nil)
        #expect(request.url?.path == "/api/assets/viewer-full-asset/original")
        #expect(request.url?.query == nil)
    }

    @Test @MainActor func viewerOriginalCacheIsRemovedAtSessionEnd() throws {
        let media = MediaLibraryController()
        media.configure(session: .fixture, activeEndpoint: AccountSession.fixture.apiURL)
        let asset = Self.timelineAsset(id: "viewer-full-cache-asset")
        let descriptor = MediaLibraryController.viewerOriginalDescriptor(for: asset)
        let request = try #require(media.imageRequest(for: descriptor))
        let image = UIGraphicsImageRenderer(size: CGSize(width: 12, height: 18)).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 12, height: 18))
        }
        let pipeline = try #require(media.pipeline)
        pipeline.cache.storeCachedImage(
            ImageContainer(image: image),
            for: request,
            caches: [.memory, .disk]
        )
        #expect(pipeline.cache.containsCachedImage(for: request, caches: [.memory]))
        #expect(pipeline.cache.containsCachedImage(for: request, caches: [.disk]))

        media.removeViewerOriginalCache(for: [asset])

        #expect(!pipeline.cache.containsCachedImage(for: request, caches: [.memory]))
        #expect(!pipeline.cache.containsCachedImage(for: request, caches: [.disk]))
    }

    @Test func viewerRenderedImageMetadataNamesItsActualSource() {
        let thumbnail = AssetViewerRenderedImageMetadata(
            source: .thumbnail,
            pixelSize: .init(width: 720, height: 1080),
            fileSizeBytes: 438_272
        )
        let preview = AssetViewerRenderedImageMetadata(
            source: .preview,
            pixelSize: .init(width: 1206, height: 1809),
            fileSizeBytes: nil,
            motionFileSizeBytes: 1_600_000
        )
        let fullSize = AssetViewerRenderedImageMetadata(
            source: .fullSize,
            pixelSize: .init(width: 1206, height: 1809),
            fileSizeBytes: 1_200_000,
            motionFileSizeBytes: 1_600_000
        )
        let original = AssetViewerRenderedImageMetadata(
            source: .original,
            pixelSize: .init(width: 4032, height: 3024),
            fileSizeBytes: 12_400_000,
            motionFileSizeBytes: 1_600_000
        )

        #expect(thumbnail.displayText.contains("Thumbnail"))
        #expect(thumbnail.displayText.contains("720 × 1,080 px"))
        #expect(!thumbnail.displayText.contains("cached"))
        #expect(preview.displayText == "Preview · 1,206 × 1,809 px")
        #expect(fullSize.displayText.contains("Full · 1,206 × 1,809 px"))
        #expect(!fullSize.displayText.contains("motion"))
        #expect(original.displayText.contains("Original · 4,032 × 3,024 px"))
        #expect(original.displayText.components(separatedBy: " · ").count == 3)
        #expect(original.displayText.contains("incl. motion"))
    }

    @Test func viewerRenderedImageMetadataHasAStableLoadingPresentation() {
        #expect(
            AssetViewerRenderedImageMetadata.loadingDisplayText
                == "Loading details…"
        )
    }

    @Test func viewerVideoPlaybackMetadataDescribesThePreparedFile() {
        let metadata = AssetViewerVideoPlaybackMetadata(
            fileSizeBytes: 42_800_000,
            pixelSize: .init(width: 1920, height: 1080),
            frameRate: 29.97,
            videoCodec: "H.264",
            videoBitrate: 8_250_000,
            audioCodec: "AAC",
            dynamicRange: .hdr
        )

        #expect(metadata.fileDescription == "Playback · 42.8 MB")
        #expect(metadata.displayText == "1,920 × 1,080 px · 29.97 fps · H.264 · 8.2 Mbps · AAC")
        #expect(metadata.dynamicRange.rawValue == "HDR")
    }

    @Test func viewerMediaGeometryStartsAtTheFullViewportAndReservesSpaceOnlyForInfo() {
        let viewportSize = CGSize(width: 402, height: 874)
        let safeAreaInsets = UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0)

        let standard = AssetViewerMediaGeometry.mediaRect(
            viewportSize: viewportSize,
            safeAreaInsets: safeAreaInsets,
            infoProgress: 0,
            topChromeHeight: 60,
            shownInfoBottomInset: 68
        )
        let info = AssetViewerMediaGeometry.mediaRect(
            viewportSize: viewportSize,
            safeAreaInsets: safeAreaInsets,
            infoProgress: 1,
            topChromeHeight: 60,
            shownInfoBottomInset: 68
        )

        #expect(standard == CGRect(origin: .zero, size: viewportSize))
        #expect(info == CGRect(x: 0, y: 122, width: 402, height: 650))
    }

    @Test func landscapeVideoInfoGeometryLeavesTheBottomAvailableToTheInfoColumn() {
        let viewportSize = CGSize(width: 874, height: 402)
        let safeAreaInsets = UIEdgeInsets(top: 0, left: 62, bottom: 21, right: 62)

        let standard = AssetViewerMediaGeometry.landscapeVideoInfoRect(
            viewportSize: viewportSize,
            safeAreaInsets: safeAreaInsets,
            infoProgress: 0,
            topChromeHeight: 60
        )
        let info = AssetViewerMediaGeometry.landscapeVideoInfoRect(
            viewportSize: viewportSize,
            safeAreaInsets: safeAreaInsets,
            infoProgress: 1,
            topChromeHeight: 60
        )

        #expect(standard == CGRect(origin: .zero, size: viewportSize))
        #expect(info == CGRect(x: 62, y: 60, width: 750, height: 321))
    }

    @Test func viewerInfoFitAnimationIsDisabledOnlyDuringDirectManipulation() {
        #expect(AssetViewerMediaGeometry.animatesFitChanges(infoDragTranslation: 0))
        #expect(!AssetViewerMediaGeometry.animatesFitChanges(infoDragTranslation: -72))
        #expect(!AssetViewerMediaGeometry.animatesFitChanges(infoDragTranslation: 72))
    }

    @Test func memoryViewerMatchesMemoryRowAndBottomNavigationSpacing() {
        let phonePanel = AssetViewerMemoryGeometry.panelRect(
            viewportSize: CGSize(width: 402, height: 874),
            safeAreaInsets: UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0),
            bottomNavigationTop: 790,
            memoryRowBottom: 180,
            isPad: false
        )
        let phone = AssetViewerMemoryGeometry.mediaRect(
            viewportSize: CGSize(width: 402, height: 874),
            safeAreaInsets: UIEdgeInsets(top: 62, left: 0, bottom: 34, right: 0),
            bottomNavigationTop: 790,
            memoryRowBottom: 180,
            isPad: false
        )
        let pad = AssetViewerMemoryGeometry.mediaRect(
            viewportSize: CGSize(width: 1366, height: 1024),
            safeAreaInsets: UIEdgeInsets(top: 24, left: 0, bottom: 20, right: 0),
            bottomNavigationTop: 940,
            memoryRowBottom: 180,
            isPad: true
        )
        let smallPhone = AssetViewerMemoryGeometry.mediaRect(
            viewportSize: CGSize(width: 375, height: 667),
            safeAreaInsets: UIEdgeInsets(top: 44, left: 0, bottom: 34, right: 0),
            bottomNavigationTop: 583,
            memoryRowBottom: 100,
            isPad: false
        )
        let landscape = AssetViewerMemoryGeometry.mediaRect(
            viewportSize: CGSize(width: 874, height: 402),
            safeAreaInsets: UIEdgeInsets(top: 0, left: 59, bottom: 21, right: 59),
            bottomNavigationTop: 338,
            memoryRowBottom: 80,
            isPad: false
        )

        #expect(phonePanel == CGRect(x: 16, y: 196, width: 370, height: 578))
        #expect(phonePanel.minY - 180 == 16)
        #expect(790 - phonePanel.maxY == 16)
        #expect(phone == CGRect(x: 40, y: 276, width: 322, height: 474))
        #expect(pad.width == 912)
        #expect(pad.midX == 683)
        #expect(pad.minY == 280)
        #expect(smallPhone == CGRect(x: 40, y: 196, width: 295, height: 347))
        #expect(landscape == CGRect(x: 99, y: 87, width: 676, height: 220))
    }

    @Test func memoryPanelOpeningInterpolatesFromCardToPanel() {
        let card = CGRect(x: 6, y: 76, width: 189, height: 124)
        let panel = CGRect(x: 16, y: 216, width: 370, height: 558)

        let start = AssetViewerMemoryGeometry.openingTransform(
            from: card,
            to: panel,
            progress: 0
        )
        let middle = AssetViewerMemoryGeometry.openingTransform(
            from: card,
            to: panel,
            progress: 0.5
        )
        let end = AssetViewerMemoryGeometry.openingTransform(
            from: card,
            to: panel,
            progress: 1
        )

        #expect(start.scale == CGSize(width: 189.0 / 370.0, height: 124.0 / 558.0))
        #expect(start.translation == CGSize(width: -100.5, height: -357))
        #expect(middle.scale == CGSize(
            width: 1 + (189.0 / 370.0 - 1) * 0.5,
            height: 1 + (124.0 / 558.0 - 1) * 0.5
        ))
        #expect(middle.translation == CGSize(width: -50.25, height: -178.5))
        #expect(end.scale == CGSize(width: 1, height: 1))
        #expect(end.translation == .zero)
    }

    @Test @MainActor func memorySessionReusesViewerWhenTheMemoryChanges() {
        let firstAsset = Self.timelineAsset(id: "memory-a")
        let secondAsset = Self.timelineAsset(id: "memory-b")
        let firstRoute = AssetViewerRoute(
            selectedAsset: firstAsset,
            initialAssets: [firstAsset],
            origin: .memory(.init(id: "first", memoryAt: .distantPast, sourceYear: 2024))
        )
        let secondRoute = AssetViewerRoute(
            selectedAsset: secondAsset,
            initialAssets: [secondAsset],
            origin: .memory(.init(id: "second", memoryAt: .distantPast, sourceYear: 2023))
        )
        let session = AssetViewerSession(route: firstRoute)

        session.replaceMemoryRoute(secondRoute)

        #expect(session.selectedAssetID == secondAsset.id)
        #expect(session.assets.map(\.id) == [secondAsset.id])
        #expect(session.origin == secondRoute.origin)
    }

    @Test func memoryViewerOutsideDismissalPreservesMemoryRowAndNavigationPassThrough() {
        let regions = AssetViewerMemoryInteractionGeometry.dismissalRects(
            viewportRect: CGRect(x: 0, y: 0, width: 402, height: 874),
            panelRect: CGRect(x: 16, y: 196, width: 370, height: 578),
            memoryRowFrame: CGRect(x: 16, y: 60, width: 180, height: 120),
            bottomNavigationTop: 790
        )

        #expect(regions.contains { $0.contains(CGPoint(x: 201, y: 40)) })
        #expect(regions.contains { $0.contains(CGPoint(x: 201, y: 188)) })
        #expect(regions.contains { $0.contains(CGPoint(x: 8, y: 400)) })
        #expect(regions.contains { $0.contains(CGPoint(x: 201, y: 782)) })
        #expect(!regions.contains { $0.contains(CGPoint(x: 100, y: 120)) })
        #expect(!regions.contains { $0.contains(CGPoint(x: 201, y: 400)) })
        #expect(!regions.contains { $0.contains(CGPoint(x: 201, y: 820)) })
    }

    @Test func memoryAutoRotationUsesThreeSecondsAndRespectsAccessibility() {
        let start = Date(timeIntervalSince1970: 100)
        let halfway = AssetViewerMemoryAutoRotation.progress(
            base: 0,
            startedAt: start,
            now: start.addingTimeInterval(1.5)
        )

        #expect(abs(halfway - 0.5) < 0.001)
        #expect(AssetViewerMemoryAutoRotation.remaining(after: 1.25) == 1.75)
        #expect(!AssetViewerMemoryAutoRotation.isEnabled(
            assetCount: 1,
            reduceMotion: false,
            voiceOverEnabled: false
        ))
        #expect(!AssetViewerMemoryAutoRotation.isEnabled(
            assetCount: 3,
            reduceMotion: true,
            voiceOverEnabled: false
        ))
        #expect(!AssetViewerMemoryAutoRotation.isEnabled(
            assetCount: 3,
            reduceMotion: false,
            voiceOverEnabled: true
        ))
        #expect(AssetViewerMemoryAutoRotation.isEnabled(
            assetCount: 3,
            reduceMotion: false,
            voiceOverEnabled: false
        ))
    }

    @Test func memoryCardAlwaysShowsAnItemCount() {
        #expect(TimelineMemoryCardPresentation.itemCountLabel(1) == "1 item")
        #expect(TimelineMemoryCardPresentation.itemCountLabel(2) == "2 items")
    }

    @Test func memoryBoundarySwipeMovesOnlyPastTheFirstOrLastItem() {
        #expect(AssetViewerMemoryBoundaryNavigation.offset(
            selectedIndex: 2,
            assetCount: 3,
            translation: CGSize(width: -54, height: 8),
            predictedEndTranslation: CGSize(width: -90, height: 12)
        ) == 1)
        #expect(AssetViewerMemoryBoundaryNavigation.offset(
            selectedIndex: 0,
            assetCount: 3,
            translation: CGSize(width: 54, height: 8),
            predictedEndTranslation: CGSize(width: 90, height: 12)
        ) == -1)
        #expect(AssetViewerMemoryBoundaryNavigation.offset(
            selectedIndex: 1,
            assetCount: 3,
            translation: CGSize(width: -80, height: 4),
            predictedEndTranslation: CGSize(width: -120, height: 6)
        ) == nil)
        #expect(AssetViewerMemoryBoundaryNavigation.offset(
            selectedIndex: 2,
            assetCount: 3,
            translation: CGSize(width: -20, height: 4),
            predictedEndTranslation: CGSize(width: -30, height: 6)
        ) == nil)
    }

    @Test func memoryAssetResolutionPreservesServerOrderAndDeduplicatesIDs() {
        let assets = [
            Self.timelineAsset(id: "third"),
            Self.timelineAsset(id: "first"),
            Self.timelineAsset(id: "second"),
        ]

        let resolved = PhotosTimelineStore.orderedMemoryAssets(
            assetIDs: ["first", "missing", "second", "first", "third"],
            candidates: assets
        )

        #expect(resolved.map(\.id) == ["first", "second", "third"])
    }

    @Test @MainActor func memoryAssetResolutionUsesBootstrappedCatalogSynchronously() {
        let bucketID = TimelineBucketID(rawValue: "2025-10-01")
        let first = Self.timelineAsset(id: "first")
        let second = Self.timelineAsset(id: "second")
        let store = PhotosTimelineStore(reader: PreviewTimelineReader())
        store.bootstrap(TimelineBootstrapSnapshot(
            generation: 1,
            summaries: [TimelineBucketSummary(id: bucketID, assetCount: 2)],
            assetsByBucket: [bucketID: [first, second]],
            groupedCatalogs: TimelineGroupedCatalogCache(),
            isComplete: true
        ))
        let memory = TimelineMemorySummary(
            id: "memory",
            memoryAt: Date(timeIntervalSince1970: 1_761_433_200),
            sourceYear: 2025,
            assets: [
                TimelineMemoryAssetSummary(
                    id: second.id,
                    revision: second.thumbnailRevision,
                    mediaKind: second.mediaKind
                ),
                TimelineMemoryAssetSummary(
                    id: first.id,
                    revision: first.thumbnailRevision,
                    mediaKind: first.mediaKind
                ),
            ]
        )

        #expect(store.cachedMemoryAssets(for: memory).map(\.id) == ["second", "first"])
    }

    @Test func viewerDownwardDragRoutesByItsStartingRegionWhenInfoIsShown() {
        let mediaRect = CGRect(x: 0, y: 122, width: 402, height: 360)

        #expect(AssetViewerVerticalDragRouting.resolve(
            lockedRoute: nil,
            translationHeight: 80,
            startLocation: CGPoint(x: 201, y: 300),
            mediaRect: mediaRect,
            showsInfo: true
        ) == .viewerDismissal)
        let panelRoute = AssetViewerVerticalDragRouting.resolve(
            lockedRoute: nil,
            translationHeight: 80,
            startLocation: CGPoint(x: 201, y: 600),
            mediaRect: mediaRect,
            showsInfo: true
        )
        #expect(panelRoute == .infoPanel)
        #expect(AssetViewerVerticalDragRouting.resolve(
            lockedRoute: panelRoute,
            translationHeight: 160,
            startLocation: CGPoint(x: 201, y: 600),
            mediaRect: CGRect(x: 0, y: 122, width: 402, height: 560),
            showsInfo: true
        ) == .infoPanel)
        #expect(AssetViewerVerticalDragRouting.resolve(
            lockedRoute: nil,
            translationHeight: -80,
            startLocation: CGPoint(x: 201, y: 300),
            mediaRect: mediaRect,
            showsInfo: true
        ) == .infoPanel)
    }

    @Test func scrolledInfoOwnsSwipeUntilNextGestureAtTop() {
        let media = CGRect(x: 0, y: 0, width: 400, height: 400)
        let panel = CGPoint(x: 200, y: 500)
        let route = AssetViewerVerticalDragRouting.resolve(
            lockedRoute: nil, translationHeight: 80, startLocation: panel,
            mediaRect: media, showsInfo: true, infoScrollDismissalBlocked: true
        )
        #expect(route == .infoScroll)
        #expect(AssetViewerVerticalDragRouting.resolve(
            lockedRoute: route, translationHeight: 200, startLocation: panel,
            mediaRect: media, showsInfo: true, infoScrollDismissalBlocked: false
        ) == .infoScroll)
        #expect(AssetViewerVerticalDragRouting.resolve(
            lockedRoute: nil, translationHeight: 80, startLocation: panel,
            mediaRect: media, showsInfo: true, infoScrollDismissalBlocked: false
        ) == .infoPanel)
        #expect(AssetViewerVerticalDragRouting.resolve(
            lockedRoute: nil, translationHeight: 80, startLocation: CGPoint(x: 200, y: 200),
            mediaRect: media, showsInfo: true, infoScrollDismissalBlocked: true
        ) == .viewerDismissal)
    }

    @Test func viewerSwipeKeepsItsFirstClearAxisThroughThumbArc() {
        #expect(AssetViewerDragAxis.resolve(CGSize(width: 1, height: 0)) == nil)
        #expect(AssetViewerDragAxis.resolve(CGSize(width: 0, height: -1)) == nil)
        #expect(AssetViewerDragAxis.resolve(CGSize(width: -18, height: -18)) == nil)
        let vertical = AssetViewerDragAxis.resolve(CGSize(width: -8, height: -24))
        #expect(vertical == .vertical)
        #expect(AssetViewerDragAxis.resolve(CGSize(width: -130, height: -90), lockedAxis: vertical) == .vertical)
        let horizontal = AssetViewerDragAxis.resolve(CGSize(width: -24, height: -8))
        #expect(horizontal == .horizontal)
        #expect(AssetViewerDragAxis.resolve(CGSize(width: -90, height: -130), lockedAxis: horizontal) == .horizontal)
    }

    @Test func memoryViewerAcceptsUpwardAndDownwardDismissalDrags() {
        let mediaRect = CGRect(x: 40, y: 276, width: 322, height: 474)
        let start = CGPoint(x: 201, y: 500)

        #expect(AssetViewerVerticalDragRouting.resolve(
            lockedRoute: nil,
            translationHeight: -80,
            startLocation: start,
            mediaRect: mediaRect,
            showsInfo: false,
            allowsUpwardDismissal: true
        ) == .viewerDismissal)
        #expect(AssetViewerVerticalDragRouting.resolve(
            lockedRoute: nil,
            translationHeight: 80,
            startLocation: start,
            mediaRect: mediaRect,
            showsInfo: false,
            allowsUpwardDismissal: true
        ) == .viewerDismissal)
        #expect(AssetViewerDismissalGeometry.dismissalDistance(
            translationHeight: -80,
            allowsUpward: true
        ) == 80)
        #expect(AssetViewerDismissalGeometry.dismissalDistance(
            translationHeight: -80,
            allowsUpward: false
        ) == 0)
    }

    @Test func viewerDismissalGeometryTracksTheFingerAndShrinksFromItsTouchPoint() {
        let viewport = CGSize(width: 402, height: 874)
        let start = CGPoint(x: 100.5, y: 437)

        #expect(AssetViewerDismissalGeometry.progress(
            translationHeight: 0,
            viewportHeight: viewport.height
        ) == 0)
        #expect(AssetViewerDismissalGeometry.scale(
            translationHeight: 180,
            viewportHeight: viewport.height
        ) < 1)
        #expect(abs(AssetViewerDismissalGeometry.scale(
            translationHeight: 1000,
            viewportHeight: viewport.height
        ) - 0.82) < 0.000_001)

        #expect(!AssetViewerDismissalGeometry.shouldComplete(translationHeight: 27, predictedEndTranslationHeight: 200))
        #expect(AssetViewerDismissalGeometry.shouldComplete(translationHeight: 20, predictedEndTranslationHeight: 20, allowsLightDismissal: true))
        let anchor = AssetViewerDismissalGeometry.anchor(
            startLocation: start,
            viewportSize: viewport
        )
        #expect(abs(anchor.x - 0.25) < 0.000_001)
        #expect(abs(anchor.y - 0.5) < 0.000_001)
        #expect(!AssetViewerDismissalGeometry.shouldComplete(
            translationHeight: 12,
            predictedEndTranslationHeight: 40
        ))
        #expect(AssetViewerDismissalGeometry.shouldComplete(
            translationHeight: 100,
            predictedEndTranslationHeight: 100
        ))
        #expect(AssetViewerDismissalGeometry.shouldComplete(
            translationHeight: 48,
            predictedEndTranslationHeight: 220
        ))
    }

    @Test func viewerDismissalLandingKeepsTheDraggedAssetAtTheTimelineCell() {
        let viewport = CGSize(width: 402, height: 874)
        let image = CGRect(x: 0, y: 336, width: 402, height: 201)
        let target = CGRect(x: 210, y: 660, width: 90, height: 90)
        let anchor = UnitPoint(x: 0.25, y: 0.5)
        let landing = AssetViewerDismissalGeometry.landingTransform(
            imageRect: image,
            targetRect: target,
            viewportSize: viewport,
            anchor: anchor
        )
        let pivot = CGPoint(x: anchor.x * viewport.width, y: anchor.y * viewport.height)
        let landedCenter = CGPoint(
            x: pivot.x + landing.scale * (image.midX - pivot.x) + landing.translation.width,
            y: pivot.y + landing.scale * (image.midY - pivot.y) + landing.translation.height
        )
        #expect(abs(landedCenter.x - target.midX) < 0.001)
        #expect(abs(landedCenter.y - target.midY) < 0.001)
        #expect(abs(image.width * landing.scale - target.width) < 0.001)
    }

    @Test func viewerDismissalFillsSquareGridCellWithoutStretchingAsset() {
        let viewport = CGSize(width: 402, height: 874)
        let image = CGRect(x: 0, y: 336, width: 402, height: 201)
        let target = CGRect(x: 210, y: 660, width: 90, height: 90)
        let landing = AssetViewerDismissalGeometry.landingTransform(
            imageRect: image,
            targetRect: target,
            viewportSize: viewport,
            anchor: .center,
            fillsTarget: true
        )
        let landedCenter = CGPoint(
            x: viewport.width / 2 + landing.scale * (image.midX - viewport.width / 2)
                + landing.translation.width,
            y: viewport.height / 2 + landing.scale * (image.midY - viewport.height / 2)
                + landing.translation.height
        )
        #expect(abs(landedCenter.x - target.midX) < 0.001)
        #expect(abs(landedCenter.y - target.midY) < 0.001)
        #expect(abs(image.height * landing.scale - target.height) < 0.001)
        #expect(image.width * landing.scale > target.width)
    }

    @Test func viewerSquareOpeningClipExpandsContinuously() {
        let viewport = CGRect(x: 0, y: 0, width: 402, height: 874)
        let tile = CGRect(x: 210, y: 660, width: 90, height: 90)

        #expect(AssetViewerTransitionClipShape(target: tile, progress: 0)
            .path(in: viewport).boundingRect == viewport)
        #expect(AssetViewerTransitionClipShape(target: tile, progress: 0.5)
            .path(in: viewport).boundingRect == CGRect(x: 105, y: 330, width: 246, height: 482))
        #expect(AssetViewerTransitionClipShape(target: tile, progress: 1)
            .path(in: viewport).boundingRect == tile)
    }

    @Test func viewerSquareReturnCropFinishesAtLandingMidpoint() {
        let image = CGRect(x: 0, y: 336, width: 402, height: 201)
        let tile = CGRect(x: 210, y: 660, width: 90, height: 90)
        let landing = AssetViewerDismissalGeometry.landingTransform(
            imageRect: image,
            targetRect: tile,
            viewportSize: CGSize(width: 402, height: 874),
            anchor: .center,
            fillsTarget: true
        )
        let cropSize = AssetViewerDismissalGeometry.sourceCropSize(
            imageRect: image,
            targetRect: tile,
            landingScale: landing.scale
        )
        let crop = AssetViewerDismissalGeometry.croppedImageRect(
            image,
            targetSize: cropSize,
            progress: 1
        )
        #expect(crop.height == image.height)
        #expect(abs(crop.width * landing.scale - tile.width) < 0.001)
        #expect(abs(crop.height * landing.scale - tile.height) < 0.001)
        #expect(crop.midX == image.midX)
        #expect(crop.midY == image.midY)
    }

    @Test func viewerRenderedPixelsStayCenteredForWidthAndHeightBoundAssets() {
        let viewport = CGRect(x: 0, y: 0, width: 402, height: 874)
        let widthBound = AssetViewerMediaGeometry.renderedPixelRect(
            pixelSize: CGSize(width: 400, height: 200),
            in: viewport
        )
        let heightBound = AssetViewerMediaGeometry.renderedPixelRect(
            pixelSize: CGSize(width: 100, height: 400),
            in: viewport
        )

        #expect(widthBound.midX == viewport.midX)
        #expect(widthBound.midY == viewport.midY)
        #expect(abs(widthBound.width - viewport.width) < 0.000_001)
        #expect(heightBound.midX == viewport.midX)
        #expect(heightBound.midY == viewport.midY)
        #expect(abs(heightBound.height - viewport.height) < 0.000_001)
    }

    @Test @MainActor func viewerPreviewCanSeedRecreatedPageFromMemory() throws {
        let media = MediaLibraryController()
        media.configure(session: .fixture, activeEndpoint: AccountSession.fixture.apiURL)
        let asset = Self.timelineAsset(id: "viewer-memory-asset")
        let targetPixels = MediaPixelSize(width: 1206, height: 2622)
        let descriptor = MediaLibraryController.viewerPreviewDescriptor(
            for: asset,
            targetPixels: targetPixels
        )
        let request = try #require(media.imageRequest(for: descriptor))
        let image = UIGraphicsImageRenderer(size: CGSize(width: 12, height: 18)).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 12, height: 18))
        }
        let pipeline = try #require(media.pipeline)
        pipeline.cache.storeCachedImage(
            ImageContainer(image: image),
            for: request,
            caches: [.memory]
        )

        let cached = try #require(media.cachedViewerPreview(
            for: asset,
            targetPixels: targetPixels
        ))
        #expect(cached.image === image)
        #expect(cached.isFinal)
    }

    @Test @MainActor func alreadyCachedVideoPosterCanSeedSystemArtworkWithoutAnotherLoad() async throws {
        let media = MediaLibraryController()
        media.configure(session: .fixture, activeEndpoint: AccountSession.fixture.apiURL)
        let asset = Self.timelineAsset(id: "already-loaded-video-poster", mediaKind: .video)
        let targetPixels = MediaPixelSize(width: 1206, height: 2622)
        let descriptor = MediaLibraryController.viewerPreviewDescriptor(for: asset, targetPixels: targetPixels)
        let request = try #require(media.imageRequest(for: descriptor))
        let image = UIGraphicsImageRenderer(size: CGSize(width: 12, height: 18)).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 12, height: 18))
        }
        let pipeline = try #require(media.pipeline)
        pipeline.cache.storeCachedImage(ImageContainer(image: image), for: request, caches: [.memory])

        // Selection can happen after the neighboring poster's completion fired.
        // Seed the new player from memory rather than waiting for another completion.
        let session = VideoPlaybackSession(assetID: asset.id)
        let item = AVPlayerItem(asset: AVMutableComposition())
        session.player.replaceCurrentItem(with: item)
        defer { session.close() }
        session.updateNowPlayingTitle(filename: "Video.mov", caption: nil)
        let cached = try #require(media.cachedViewerTransitionImage(for: asset, targetPixels: targetPixels))
        session.updateNowPlayingArtwork(cached, onlyIfMissing: true)

        let metadata = try #require(item.externalMetadata.first { $0.identifier == .commonIdentifierArtwork })
        let artworkData = try await metadata.load(.dataValue)
        let data = try #require(artworkData)
        let artwork = try #require(UIImage(data: data))
        #expect(artwork.size == image.size)
        #expect(session.player.currentItem === item)
    }

    @Test @MainActor func progressiveViewerPreviewDoesNotSuppressFinalLoad() throws {
        let media = MediaLibraryController()
        media.configure(session: .fixture, activeEndpoint: AccountSession.fixture.apiURL)
        let asset = Self.timelineAsset(id: "viewer-progressive-asset")
        let targetPixels = MediaPixelSize(width: 1206, height: 2622)
        let descriptor = MediaLibraryController.viewerPreviewDescriptor(
            for: asset,
            targetPixels: targetPixels
        )
        let request = try #require(media.imageRequest(for: descriptor))
        let image = UIGraphicsImageRenderer(size: CGSize(width: 12, height: 18)).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 12, height: 18))
        }
        var progressive = ImageContainer(image: image)
        progressive.isPreview = true
        let pipeline = try #require(media.pipeline)
        pipeline.cache.storeCachedImage(progressive, for: request, caches: [.memory])

        let cached = try #require(media.cachedViewerPreview(
            for: asset,
            targetPixels: targetPixels
        ))
        #expect(cached.image === image)
        #expect(!cached.isFinal)
    }

    @Test @MainActor func viewerCanLoadManagedThumbnailWithoutActiveRoute() async throws {
        let media = MediaLibraryController()
        media.configure(session: .fixture, activeEndpoint: nil)
        let asset = Self.timelineAsset(id: "offline-viewer-asset")
        let image = UIGraphicsImageRenderer(size: CGSize(width: 12, height: 18)).image { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 12, height: 18))
        }
        let data = try #require(image.jpegData(compressionQuality: 0.8))
        let directory = FileManager.default.temporaryDirectory
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: LibraryThumbnailCache.displayThumbnailFilename(assetID: asset.id, updatedAt: asset.thumbnailRevision))
        try data.write(to: file)
        media.registerWarmedThumbnails([
            .init(
                assetID: asset.id,
                sourceRevision: asset.thumbnailRevision.ISO8601Format(),
                fileURL: file
            ),
        ])

        let target = MediaPixelSize(width: 1206, height: 2622)
        let fallback = try #require(media.viewerThumbnailFallbackRequest(
            for: asset,
            targetPixels: target
        ))
        #expect(media.imageRequest(for: MediaLibraryController.viewerPreviewDescriptor(
            for: asset,
            targetPixels: target
        )) == nil)
        let pipeline = try #require(media.pipeline)
        let response = try await pipeline.imageTask(with: fallback).response
        #expect(response.image.size.width > 0)
        #expect(response.image.size.height > 0)
    }

    @Test @MainActor func reusedThumbnailRequestHasDistinctIdentityAndBoundedDecode() throws {
        let media = MediaLibraryController()
        media.configure(session: .fixture, activeEndpoint: AccountSession.fixture.apiURL)
        let first = MediaRequestDescriptor(
            assetID: "first",
            updatedAt: .now,
            derivative: .thumbnail,
            targetPixels: .init(width: 300, height: 200)
        )
        let second = MediaRequestDescriptor(
            assetID: "second",
            updatedAt: .now,
            derivative: .thumbnail,
            targetPixels: .init(width: 300, height: 200)
        )
        let firstRequest = try #require(media.imageRequest(for: first))
        let secondRequest = try #require(media.imageRequest(for: second))

        #expect(firstRequest.imageID != secondRequest.imageID)
        #expect(firstRequest.thumbnail != nil)
        #expect(secondRequest.thumbnail != nil)
    }

    @Test func identicalNukeRequestsCoalesceIntoOneTransportLoad() async throws {
        let loader = CountingDataLoader()
        let pipeline = ImagePipeline {
            $0.dataLoader = loader
            $0.imageCache = nil
            $0.dataCache = nil
            $0.isTaskCoalescingEnabled = true
        }
        let request = try ImageRequest(url: url("https://photos.example.com/media.jpg"))

        async let first = pipeline.data(for: request)
        async let second = pipeline.data(for: request)
        _ = try await (first, second)

        #expect(loader.loadCount == 1)
    }

    @Test func timelineWorkingSetExpiresWarmEntriesAndKeepsNewest() async {
        let workingSet = TimelineWorkingSet<String>(
            limits: .init(byteBudget: 20, hardByteCap: 30, warmLifetime: 10)
        )
        await workingSet.insert("warm", for: "warm", byteCost: 10, tier: .warm, now: 0)
        await workingSet.insert("new", for: "new", byteCost: 10, tier: .newest, now: 0)

        await workingSet.expire(now: 11)

        #expect(await workingSet.value(for: "warm", now: 11) == nil)
        #expect(await workingSet.value(for: "new", now: 11) == "new")
    }

    @Test func timelineWorkingSetTouchExtendsWarmExpiry() async {
        let workingSet = TimelineWorkingSet<String>(
            limits: .init(byteBudget: 20, hardByteCap: 30, warmLifetime: 10)
        )
        await workingSet.insert("warm", for: "warm", byteCost: 10, tier: .warm, now: 0)
        _ = await workingSet.value(for: "warm", now: 8)
        await workingSet.expire(now: 15)

        #expect(await workingSet.value(for: "warm", now: 15) == "warm")
    }

    @Test func timelineWorkingSetRejectsSupersededViewportGeneration() async {
        let workingSet = TimelineWorkingSet<String>()
        let stale = await workingSet.beginViewportGeneration()
        _ = await workingSet.beginViewportGeneration()

        await workingSet.insert(
            "stale",
            for: "asset",
            byteCost: 1,
            tier: .viewport,
            generation: stale,
            now: 0
        )

        #expect(await workingSet.isEmpty)
    }

    @Test func timelineWorkingSetHonorsByteCapAndMemoryPressure() async {
        let workingSet = TimelineWorkingSet<String>(
            limits: .init(byteBudget: 10, hardByteCap: 20, warmLifetime: 100)
        )
        let generation = await workingSet.beginViewportGeneration()
        await workingSet.insert("visible", for: "visible", byteCost: 10, tier: .viewport, generation: generation, now: 0)
        await workingSet.insert("older", for: "older", byteCost: 15, tier: .warm, now: 1)

        #expect(await workingSet.value(for: "visible", now: 2) == "visible")
        #expect(await workingSet.value(for: "older", now: 2) == nil)

        await workingSet.insert("warm", for: "warm", byteCost: 5, tier: .warm, now: 3)
        await workingSet.handleMemoryPressure()
        #expect(await workingSet.count == 1)
    }

    @Test func timelineWorkingSetHardCapAlsoBoundsViewportEntries() async {
        let workingSet = TimelineWorkingSet<String>(
            limits: .init(byteBudget: 20, hardByteCap: 20, warmLifetime: 100)
        )
        let generation = await workingSet.beginViewportGeneration()
        await workingSet.insert("older", for: "older", byteCost: 15, tier: .viewport, generation: generation, now: 0)
        await workingSet.insert("newer", for: "newer", byteCost: 15, tier: .viewport, generation: generation, now: 1)

        #expect(await workingSet.value(for: "older", now: 2) == nil)
        #expect(await workingSet.value(for: "newer", now: 2) == "newer")
        #expect(await workingSet.byteCount == 15)
    }

    @Test func timelineResidencyAcceptsOnlyBoundedFinalThumbnails() async {
        let asset = Self.timelineAsset(id: "asset")
        let residency = TimelineThumbnailResidency(
            limits: .init(byteBudget: 10000, hardByteCap: 10000, warmLifetime: 45)
        )
        await residency.updatePlan(.init(
            newestAssets: [asset],
            viewportAssets: [],
            prefetchAssets: []
        ))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: .init(width: 10, height: 10), format: format).image { context in
            UIColor.white.setFill()
            context.fill(.init(x: 0, y: 0, width: 10, height: 10))
        }
        let container = ImageContainer(image: image)
        let previewContainer = ImageContainer(image: image, isPreview: true)
        let valid = MediaRequestDescriptor(
            assetID: asset.id,
            updatedAt: asset.thumbnailRevision,
            derivative: .thumbnail,
            targetPixels: .init(width: 300, height: 300)
        )

        #expect(await residency.retain(container, for: .init(
            assetID: asset.id,
            updatedAt: asset.thumbnailRevision,
            derivative: .preview,
            targetPixels: .init(width: 300, height: 300)
        )) == false)
        #expect(await residency.retain(container, for: .init(
            assetID: asset.id,
            updatedAt: asset.thumbnailRevision,
            derivative: .thumbnail,
            targetPixels: nil
        )) == false)
        #expect(await residency.retain(container, for: .init(
            assetID: asset.id,
            updatedAt: asset.thumbnailRevision,
            derivative: .thumbnail,
            targetPixels: .init(width: TimelineThumbnailResidency.maximumThumbnailDimension + 1, height: 300)
        )) == false)
        #expect(await residency.retain(previewContainer, for: valid) == false)
        #expect(await residency.retain(container, for: valid))
        #expect(await residency.count == 1)
        #expect(await residency.byteCount == 400)
    }

    @Test func timelineResidencyReplacesStaleThumbnailRevisions() async {
        let oldRevision = Date(timeIntervalSince1970: 1)
        let newRevision = Date(timeIntervalSince1970: 2)
        let oldAsset = Self.timelineAsset(id: "asset", thumbnailRevision: oldRevision)
        let newAsset = Self.timelineAsset(id: "asset", thumbnailRevision: newRevision)
        let residency = TimelineThumbnailResidency(
            limits: .init(byteBudget: 10000, hardByteCap: 10000, warmLifetime: 45)
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: .init(width: 10, height: 10), format: format).image { context in
            UIColor.white.setFill()
            context.fill(.init(x: 0, y: 0, width: 10, height: 10))
        }
        let container = ImageContainer(image: image)
        let oldDescriptor = MediaRequestDescriptor(
            assetID: oldAsset.id,
            updatedAt: oldRevision,
            derivative: .thumbnail,
            targetPixels: .init(width: 300, height: 300)
        )
        let newDescriptor = MediaRequestDescriptor(
            assetID: newAsset.id,
            updatedAt: newRevision,
            derivative: .thumbnail,
            targetPixels: .init(width: 300, height: 300)
        )

        await residency.updatePlan(.init(
            newestAssets: [oldAsset],
            viewportAssets: [],
            prefetchAssets: []
        ))
        #expect(await residency.retain(container, for: oldDescriptor))

        await residency.updatePlan(.init(
            newestAssets: [newAsset],
            viewportAssets: [],
            prefetchAssets: []
        ))
        #expect(await residency.isEmpty)
        #expect(await residency.retain(container, for: oldDescriptor) == false)
        #expect(await residency.retain(container, for: newDescriptor))
    }

    @Test func timelineResidencyRejectsStaleAccountGenerationWork() async {
        let asset = Self.timelineAsset(id: "shared-id")
        let residency = TimelineThumbnailResidency(
            limits: .init(byteBudget: 10000, hardByteCap: 10000, warmLifetime: 45)
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: .init(width: 10, height: 10), format: format).image { context in
            UIColor.white.setFill()
            context.fill(.init(x: 0, y: 0, width: 10, height: 10))
        }
        let descriptor = MediaRequestDescriptor(
            assetID: asset.id,
            updatedAt: asset.thumbnailRevision,
            derivative: .thumbnail,
            targetPixels: .init(width: 300, height: 300)
        )
        let plan = TimelineResidencyPlan(
            newestAssets: [asset],
            viewportAssets: [],
            prefetchAssets: []
        )

        await residency.updatePlan(plan, scopeGeneration: 1)
        await residency.updatePlan(plan, scopeGeneration: 2)
        await residency.advance(to: 1)

        #expect(await residency.retain(ImageContainer(image: image), for: descriptor, scopeGeneration: 1) == false)
        #expect(await residency.retain(ImageContainer(image: image), for: descriptor, scopeGeneration: 2))
    }

    @Test @MainActor func residencyPlanUsesBucketLocalPagesAndCrossBucketNeighbors() async {
        let reader = PagingTimelineReader()
        let store = PhotosTimelineStore(reader: reader)
        await store.load()
        await store.loadBucket(reader.olderBucketID)

        let plan = store.residencyPlan(visibleAssetIDs: ["new-64", "old-0"])

        #expect(plan.newestAssets.count == 65)
        #expect(plan.viewportAssets.count == 67)
        #expect(plan.viewportAssets.first?.id == "new-0")
        #expect(plan.viewportAssets.last?.id == "old-1")
        #expect(plan.prefetchAssets.map(\.id) == (0 ..< 64).map { "new-\($0)" })
    }

    @Test func mediaDownloadStreamsToOwnedTemporaryFileWithAuthentication() async throws {
        let recorder = RequestRecorder()
        let source = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try Data("media".utf8).write(to: source)
        let transport = MediaDownloadTransport { request in
            await recorder.record(request)
            let response = try #require(HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "image/jpeg"]
            ))
            return (source, response)
        }
        let service = MediaDownloadService(
            token: "secret",
            namespace: UUID().uuidString,
            transport: transport
        )

        let result = try await service.download(
            from: url("https://photos.example.com/api/assets/id/original"),
            fallbackFilename: "photo.jpg"
        )

        #expect(try Data(contentsOf: result.fileURL) == Data("media".utf8))
        #expect(await recorder.authorization == "Bearer secret")
        await service.removeTemporaryDownloads()
    }

    @Test func mediaDownloadPropagatesCancellation() async throws {
        let service = MediaDownloadService(
            token: "secret",
            namespace: UUID().uuidString,
            transport: .init { _ in
                try await Task.sleep(for: .seconds(10))
                throw CancellationError()
            }
        )
        let task = Task {
            try await service.download(
                from: url("https://photos.example.com/api/assets/id/original"),
                fallbackFilename: "photo.jpg"
            )
        }
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Expected download cancellation")
        } catch is CancellationError {
            // Expected.
        }
        await service.removeTemporaryDownloads()
    }

    @Test func mediaDownloadRemovesOnlyItsOwnedTemporaryFile() async throws {
        let source = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try Data("video".utf8).write(to: source)
        let responseURL = try url("https://photos.example.com/api/assets/id/video/playback")
        let transport = MediaDownloadTransport { _ in
            let response = try #require(HTTPURLResponse(
                url: responseURL,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "video/mp4"]
            ))
            return (source, response)
        }
        let service = MediaDownloadService(
            token: "secret",
            namespace: UUID().uuidString,
            transport: transport
        )
        let downloaded = try await service.download(from: responseURL, fallbackFilename: "video.mp4")
        let unrelated = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try Data("keep".utf8).write(to: unrelated)

        await service.removeTemporaryDownload(at: unrelated)
        #expect(FileManager.default.fileExists(atPath: unrelated.path))

        await service.removeTemporaryDownload(at: downloaded.fileURL)
        #expect(!FileManager.default.fileExists(atPath: downloaded.fileURL.path))

        try? FileManager.default.removeItem(at: unrelated)
        await service.removeTemporaryDownloads()
    }

    @Test func mediaDownloadReusesViewerSessionFileUntilCleanup() async throws {
        let recorder = RequestRecorder()
        let responseURL = try url("https://photos.example.com/api/assets/id/video/playback")
        let transport = MediaDownloadTransport { request in
            await recorder.record(request)
            try await Task.sleep(for: .milliseconds(50))
            let source = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            try Data("live-photo-motion".utf8).write(to: source)
            let response = try #require(HTTPURLResponse(
                url: responseURL,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "video/mp4"]
            ))
            return (source, response)
        }
        let service = MediaDownloadService(
            token: "secret",
            namespace: UUID().uuidString,
            transport: transport
        )

        async let firstRequest = service.viewerSessionDownload(
            cacheKey: "live-photo-motion",
            from: responseURL,
            fallbackFilename: "motion.mp4"
        )
        async let secondRequest = service.viewerSessionDownload(
            cacheKey: "live-photo-motion",
            from: responseURL,
            fallbackFilename: "motion.mp4"
        )
        let (first, second) = try await (firstRequest, secondRequest)

        #expect(first.fileURL == second.fileURL)
        #expect(await recorder.requestCount == 1)

        await service.removeViewerSessionDownloads()
        #expect(!FileManager.default.fileExists(atPath: first.fileURL.path))

        let third = try await service.viewerSessionDownload(
            cacheKey: "live-photo-motion",
            from: responseURL,
            fallbackFilename: "motion.mp4"
        )
        #expect(third.fileURL != first.fileURL)
        #expect(await recorder.requestCount == 2)
        await service.removeTemporaryDownloads()
    }

    @Test func multiThousandItemMediaIdentityBaseline() {
        let scope = MediaAccountScope(session: .fixture)
        let keys = (0 ..< 5000).map { index in
            MediaRequestDescriptor(
                assetID: "asset-\(index)",
                updatedAt: Date(timeIntervalSince1970: TimeInterval(index)),
                derivative: .thumbnail,
                targetPixels: .init(width: 400, height: 400)
            ).cacheKey(in: scope)
        }
        #expect(Set(keys).count == 5000)
    }

    private func url(_ value: String) throws -> URL {
        try #require(URL(string: value))
    }

    private var serverDetails: ServerDetails {
        ServerDetails(
            apiURL: AccountSession.fixture.apiURL,
            version: AccountSession.fixture.serverVersion,
            capabilities: .init(
                passwordLogin: true,
                oauth: false,
                search: true,
                smartSearch: true,
                facialRecognition: true,
                map: true
            ),
            isInitialized: true,
            isOnboarded: true,
            maintenanceMode: false,
            loginPageMessage: ""
        )
    }

    private nonisolated static func timelineAsset(
        id: String,
        thumbnailRevision: Date = .distantPast,
        mediaKind: TimelineMediaKind = .image
    ) -> TimelineAssetSummary {
        TimelineAssetSummary(
            id: id,
            ownerID: "owner",
            capturedAt: .distantPast,
            uploadedAt: .distantPast,
            localOffsetHours: 0,
            mediaKind: mediaKind,
            durationMilliseconds: nil,
            aspectRatio: 1,
            isFavorite: false,
            visibility: .timeline,
            livePhotoVideoID: nil,
            stack: nil,
            projectionType: nil,
            thumbhash: nil,
            thumbnailRevision: thumbnailRevision
        )
    }
}

private actor EndpointRecorder {
    private(set) var endpoints: [URL] = []

    func record(_ endpoint: URL) {
        endpoints.append(endpoint)
    }
}

private actor RequestRecorder {
    private(set) var authorization: String?
    private(set) var requestCount = 0

    func record(_ request: URLRequest) {
        authorization = request.value(forHTTPHeaderField: "Authorization")
        requestCount += 1
    }
}

private final class CountingDataLoader: DataLoading, @unchecked Sendable {
    private let lock = NSLock()
    private var _loadCount = 0

    var loadCount: Int {
        lock.withLock { _loadCount }
    }

    func loadData(
        with request: URLRequest,
        didReceiveData: @escaping @Sendable (Data, URLResponse) -> Void,
        completion: @escaping @Sendable (Error?) -> Void
    ) -> any Cancellable {
        lock.withLock { _loadCount += 1 }
        let work = Task {
            try? await Task.sleep(for: .milliseconds(30))
            guard !Task.isCancelled else {
                completion(CancellationError())
                return
            }
            let response = URLResponse(
                url: request.url!,
                mimeType: "image/jpeg",
                expectedContentLength: 4,
                textEncodingName: nil
            )
            didReceiveData(Data([0, 1, 2, 3]), response)
            completion(nil)
        }
        return TaskCancellable(task: work)
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.withLock { count }
    }

    func increment() {
        lock.withLock { count += 1 }
    }
}

private final class TaskCancellable: Cancellable, @unchecked Sendable {
    private let task: Task<Void, Never>

    init(task: Task<Void, Never>) {
        self.task = task
    }

    func cancel() {
        task.cancel()
    }
}

private actor PagingTimelineReader: TimelineReading {
    nonisolated let newerBucketID = TimelineBucketID(rawValue: "2026-10-01T00:00:00.000Z")
    nonisolated let olderBucketID = TimelineBucketID(rawValue: "2026-09-30T00:00:00.000Z")

    func bucketSummaries(query _: TimelineQuery) async throws -> [TimelineBucketSummary] {
        [
            .init(id: newerBucketID, assetCount: 65),
            .init(id: olderBucketID, assetCount: 2),
        ]
    }

    func assets(
        in bucketID: TimelineBucketID,
        query _: TimelineQuery
    ) async throws -> [TimelineAssetSummary] {
        if bucketID == newerBucketID {
            return (0 ..< 65).map { Self.asset(id: "new-\($0)") }
        }
        return (0 ..< 2).map { Self.asset(id: "old-\($0)") }
    }

    func memories() async throws -> [TimelineMemorySummary] {
        []
    }

    private nonisolated static func asset(id: String) -> TimelineAssetSummary {
        TimelineAssetSummary(
            id: id,
            ownerID: "owner",
            capturedAt: .distantPast,
            uploadedAt: .distantPast,
            localOffsetHours: 0,
            mediaKind: .image,
            durationMilliseconds: nil,
            aspectRatio: 1,
            isFavorite: false,
            visibility: .timeline,
            livePhotoVideoID: nil,
            stack: nil,
            projectionType: nil,
            thumbhash: nil,
            thumbnailRevision: .distantPast
        )
    }
}

private actor RefreshSupersessionTimelineReader: TimelineReading {
    private let bucketID = TimelineBucketID(rawValue: "2026-09-01T00:00:00.000Z")
    private var assetCallCount = 0
    private var delayedRefreshStarted = false
    private var delayedContinuation: CheckedContinuation<[TimelineAssetSummary], Never>?

    func bucketSummaries(query _: TimelineQuery) async throws -> [TimelineBucketSummary] {
        [.init(id: bucketID, assetCount: 2)]
    }

    func assets(
        in _: TimelineBucketID,
        query _: TimelineQuery
    ) async throws -> [TimelineAssetSummary] {
        assetCallCount += 1
        switch assetCallCount {
        case 1:
            return [Self.asset(id: "original")]
        case 2:
            return await withCheckedContinuation { continuation in
                delayedRefreshStarted = true
                delayedContinuation = continuation
            }
        default:
            return [Self.asset(id: "replacement"), Self.asset(id: "inserted")]
        }
    }

    func memories() async throws -> [TimelineMemorySummary] {
        []
    }

    func waitUntilDelayedRefreshStarts() async {
        while !delayedRefreshStarted {
            await Task.yield()
        }
    }

    func resumeDelayedRefresh() {
        delayedContinuation?.resume(returning: [Self.asset(id: "obsolete")])
        delayedContinuation = nil
    }

    private nonisolated static func asset(id: String) -> TimelineAssetSummary {
        TimelineAssetSummary(
            id: id,
            ownerID: "owner",
            capturedAt: .distantPast,
            uploadedAt: .distantPast,
            localOffsetHours: 0,
            mediaKind: .image,
            durationMilliseconds: nil,
            aspectRatio: 1,
            isFavorite: false,
            visibility: .timeline,
            livePhotoVideoID: nil,
            stack: nil,
            projectionType: nil,
            thumbhash: nil,
            thumbnailRevision: .distantPast
        )
    }
}

private actor SuspendedBackgroundSessionStore: SessionStoring {
    private var continuation: CheckedContinuation<AccountSession?, Never>?
    private(set) var loadCount = 0
    var hasPendingLoad: Bool {
        continuation != nil
    }

    func load() async -> AccountSession? {
        loadCount += 1
        guard loadCount == 1 else { return nil }
        return await withCheckedContinuation { continuation = $0 }
    }

    func completeLoad(with session: AccountSession?) {
        let pending = continuation
        continuation = nil
        pending?.resume(returning: session)
    }

    func save(_: AccountSession) {}
    func delete() {}
}

private actor MemorySessionStore: SessionStoring {
    private var session: AccountSession?
    private let loadError: SessionStoreError?
    private(set) var deleteCallCount = 0

    init(session: AccountSession?, loadError: SessionStoreError? = nil) {
        self.session = session
        self.loadError = loadError
    }

    func load() throws -> AccountSession? {
        if let loadError {
            throw loadError
        }
        return session
    }

    func storedSession() -> AccountSession? {
        session
    }

    func save(_ session: AccountSession) {
        self.session = session
    }

    func delete() {
        deleteCallCount += 1
        session = nil
    }
}

private actor SuspendedValidationService: ServerReading, SessionManaging, RouteValidating {
    private var validationStarted = false
    private(set) var validateCallCount = 0
    private var continuation: CheckedContinuation<RouteValidationResult, Never>?

    func connect(to _: String) async throws -> ServerDetails {
        fatalError("Not used by this test")
    }

    func signIn(email _: String, password _: String, server _: ServerDetails) async throws -> AccountSession {
        .fixture
    }

    func restore(_: AccountSession) async throws -> ServerDetails {
        fatalError("Not used by this test")
    }

    func signOut(_: AccountSession) async {}

    func validateRoute(endpoint _: URL, session _: AccountSession) async -> RouteValidationResult {
        validateCallCount += 1
        validationStarted = true
        return await withCheckedContinuation { continuation = $0 }
    }

    func activateRoute(endpoint _: URL, session _: AccountSession) async throws {}

    func waitUntilValidationStarts() async {
        while !validationStarted {
            await Task.yield()
        }
    }

    func resumeValidation(with result: RouteValidationResult) {
        continuation?.resume(returning: result)
        continuation = nil
    }
}

private actor SequentiallyStuckValidationService: ServerReading, SessionManaging, RouteValidating {
    private var callCount = 0
    private var continuation: CheckedContinuation<RouteValidationResult, Never>?

    func connect(to _: String) async throws -> ServerDetails {
        fatalError("Not used by this test")
    }

    func signIn(email _: String, password _: String, server _: ServerDetails) async throws -> AccountSession {
        .fixture
    }

    func restore(_: AccountSession) async throws -> ServerDetails {
        fatalError("Not used by this test")
    }

    func signOut(_: AccountSession) async {}

    func validateRoute(endpoint _: URL, session _: AccountSession) async -> RouteValidationResult {
        callCount += 1
        guard callCount == 1 else { return .reachable }
        return await withCheckedContinuation { continuation = $0 }
    }

    func activateRoute(endpoint _: URL, session _: AccountSession) async throws {}

    func waitUntilFirstValidationStarts() async {
        while continuation == nil {
            await Task.yield()
        }
    }

    func resumeFirstValidation() {
        continuation?.resume(returning: .reachable)
        continuation = nil
    }
}

private actor RestoreService: ServerReading, SessionManaging, RouteValidating {
    func connect(to _: String) async throws -> ServerDetails {
        details
    }

    func signIn(email _: String, password _: String, server _: ServerDetails) async throws -> AccountSession {
        .fixture
    }

    func restore(_: AccountSession) async throws -> ServerDetails {
        details
    }

    func signOut(_: AccountSession) async {}

    func validateRoute(endpoint _: URL, session _: AccountSession) async -> RouteValidationResult {
        .reachable
    }

    func activateRoute(endpoint _: URL, session _: AccountSession) async throws {}

    private var details: ServerDetails {
        ServerDetails(
            apiURL: AccountSession.fixture.apiURL,
            version: AccountSession.fixture.serverVersion,
            capabilities: .init(
                passwordLogin: true,
                oauth: false,
                search: true,
                smartSearch: true,
                facialRecognition: true,
                map: true
            ),
            isInitialized: true,
            isOnboarded: true,
            maintenanceMode: false,
            loginPageMessage: ""
        )
    }
}

private actor RouteRestoreService: ServerReading, SessionManaging, RouteValidating {
    private var reachableEndpoints: Set<URL>
    private(set) var restoreCallCount = 0
    private(set) var validatedEndpoints: [URL] = []

    init(reachableEndpoints: Set<URL>) {
        self.reachableEndpoints = reachableEndpoints
    }

    func setReachableEndpoints(_ endpoints: Set<URL>) {
        reachableEndpoints = endpoints
    }

    func resetValidatedEndpoints() {
        validatedEndpoints = []
    }

    func connect(to _: String) async throws -> ServerDetails {
        details
    }

    func signIn(email _: String, password _: String, server _: ServerDetails) async throws -> AccountSession {
        .fixture
    }

    func restore(_: AccountSession) async throws -> ServerDetails {
        restoreCallCount += 1
        throw URLError(.cannotConnectToHost)
    }

    func signOut(_: AccountSession) async {}

    func validateRoute(endpoint: URL, session _: AccountSession) async -> RouteValidationResult {
        validatedEndpoints.append(endpoint)
        return reachableEndpoints.contains(endpoint)
            ? .reachable
            : .failed(message: "The endpoint could not be reached.", kind: .endpointRejected)
    }

    func activateRoute(endpoint: URL, session _: AccountSession) async throws {
        guard reachableEndpoints.contains(endpoint) else {
            throw URLError(.cannotConnectToHost)
        }
    }

    private var details: ServerDetails {
        ServerDetails(
            apiURL: AccountSession.fixture.apiURL,
            version: AccountSession.fixture.serverVersion,
            capabilities: .init(
                passwordLogin: true,
                oauth: false,
                search: true,
                smartSearch: true,
                facialRecognition: true,
                map: true
            ),
            isInitialized: true,
            isOnboarded: true,
            maintenanceMode: false,
            loginPageMessage: ""
        )
    }
}

private actor SequencedRouteService: ServerReading, SessionManaging, RouteValidating {
    private var validationResults: [RouteValidationResult]
    private(set) var validateCallCount = 0
    private(set) var activatedEndpoints: [URL] = []

    init(validationResults: [RouteValidationResult]) {
        self.validationResults = validationResults
    }

    func connect(to _: String) async throws -> ServerDetails {
        details
    }

    func signIn(email _: String, password _: String, server _: ServerDetails) async throws -> AccountSession {
        .fixture
    }

    func restore(_: AccountSession) async throws -> ServerDetails {
        details
    }

    func signOut(_: AccountSession) async {}

    func validateRoute(endpoint _: URL, session _: AccountSession) async -> RouteValidationResult {
        validateCallCount += 1
        guard !validationResults.isEmpty else { return .reachable }
        return validationResults.removeFirst()
    }

    func activateRoute(endpoint: URL, session _: AccountSession) async throws {
        activatedEndpoints.append(endpoint)
    }

    private var details: ServerDetails {
        ServerDetails(
            apiURL: AccountSession.fixture.apiURL,
            version: AccountSession.fixture.serverVersion,
            capabilities: .init(
                passwordLogin: true,
                oauth: false,
                search: true,
                smartSearch: true,
                facialRecognition: true,
                map: true
            ),
            isInitialized: true,
            isOnboarded: true,
            maintenanceMode: false,
            loginPageMessage: ""
        )
    }
}
