import Foundation
import Network
import Observation
import OSLog

@MainActor
@Observable
final class AppSessionController {
    private nonisolated static let startupLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "Remmich",
        category: "StartupPerformance"
    )
    private nonisolated static let routeLogger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "Remmich",
        category: "Routing"
    )

    enum State {
        case loading
        case signedOut
        case checking
        case credentials(ServerDetails)
        case signingIn(ServerDetails)
        case signingOut
        case signedIn(AccountSession)
        case failed(message: String, server: ServerDetails?)
    }

    private(set) var state: State = .loading
    private(set) var activeRoute: ActiveConnectionRoute?
    private(set) var timelineEndpoint: URL?
    private(set) var routeStatus: ConnectionRouteStatus = .waitingForNetwork
    private(set) var connectionProfile = ConnectionProfile()
    private(set) var savedAccounts: [AccountSession] = []
    private(set) var accountActionError: String?
    private(set) var isChangingAccount = false
    private var returnAccount: AccountSession?
    private var isPreparingAccountSelection = false

    var isAddingAccount: Bool {
        returnAccount != nil
    }

    let media = MediaLibraryController()
    let locations: AssetLocationStore
    let timeline: ImmichTimelineRepository
    let assetDetails: any AssetDetailReading
    let albums: any AlbumReading & TimelineReading
    let photos: PhotosTimelineStore
    let videos: PhotosTimelineStore
    let libraryIndex: LibraryIndexController
    private let librarySyncSource: ImmichTimelineRepository
    private let libraryTransfers: LibraryTransferQueue?
    let libraryIndexStore: SQLiteLibraryIndexStore

    private let service: any ServerReading & SessionManaging & RouteValidating
    private let sessionStore: any SessionStoring
    private let profileStore: ConnectionProfileStore
    private let endpointNormalizer: any EndpointNormalizing
    private let networkMonitoringEnabled: Bool
    private let pathChangeDebounce: Duration
    private let photosForegroundRetryEnabled: Bool
    let persistentAssetDetails: CachedAssetDetailReader
    private let pathMonitor = NWPathMonitor()
    private let routeEvaluationGate = RouteEvaluationGate()
    private var isMonitoringNetwork = false
    private var hasReceivedNetworkPath = false
    private var lastNetworkPathSignature: NetworkPathSignature?
    private var validatedNetworkPathSignature: NetworkPathSignature?
    private var backupNetworkPathEvent: UUID?
    private var backupNetworkPathEventScope: MediaAccountScope?
    private var isRestoringSession = false
    private var routeGeneration = 0
    private var pendingPathChangeTask: Task<Void, Never>?
    @ObservationIgnored private var routeRecoveryTask: Task<Void, Never>?
    private var routeRecoveryID: UUID?
    @ObservationIgnored var backgroundSyncInvalidated: (() -> Void)?
    private var preparationTask: Task<Void, Never>?
    private var foregroundPreparationTask: Task<Void, Never>?
    @ObservationIgnored private var videoOpeningTask: Task<Void, Never>?
    private var preparationGeneration = 0
    private var didPrepareSession = false
    private(set) var foregroundResourcesReady = false
    private var isAppInForeground = true
    private var automaticSyncAllowed = true
    private var backgroundSyncID: UUID?
    private var backgroundSyncKind: LibraryBackgroundSyncKind?

    init(
        transfers: LibraryTransferQueue? = .shared,
        service: any ServerReading & SessionManaging & RouteValidating = ImmichServiceAdapter(),
        sessionStore: any SessionStoring = KeychainSessionStore(),
        profileStore: ConnectionProfileStore = .init(),
        libraryIndexStore: SQLiteLibraryIndexStore = .init(),
        libraryIndexPreferences: UserDefaults = .standard,
        endpointNormalizer: any EndpointNormalizing = ImmichEndpointNormalizer(),
        networkMonitoringEnabled: Bool = true,
        pathChangeDebounce: Duration = .milliseconds(400),
        timeline: ImmichTimelineRepository = .init(),
        libraryIndexFailureReporter: LibraryIndexFailureReporter? = nil
    ) {
        self.timeline = timeline
        locations = AssetLocationStore(defaults: libraryIndexPreferences, client: PhotonPlaceClient(transfers: transfers), store: libraryIndexStore)
        libraryTransfers = transfers
        self.libraryIndexStore = libraryIndexStore
        let syncSource = transfers == nil ? timeline : ImmichTimelineRepository(transfers: transfers)
        librarySyncSource = syncSource
        libraryIndex = LibraryIndexController(
            source: syncSource,
            collectionSource: timeline,
            store: libraryIndexStore,
            media: media,
            assetDetails: syncSource,
            locations: locations,
            transfers: transfers,
            preferences: libraryIndexPreferences,
            failureReporter: libraryIndexFailureReporter
        )
        let persistentAssetDetails = CachedAssetDetailReader(
            source: timeline,
            store: libraryIndexStore
        )
        self.persistentAssetDetails = persistentAssetDetails
        let arguments = ProcessInfo.processInfo.arguments
        photosForegroundRetryEnabled = !arguments.contains("-ui-testing-photos-retry")
        let previewMode: PreviewTimelineReader.Mode = if arguments.contains("-ui-testing-photos-empty") {
            .empty
        } else if arguments.contains("-ui-testing-photos-retry") {
            .retryableInitialFailure
        } else {
            .loaded
        }
        let previewReader: PreviewTimelineReader? = if arguments.contains("-ui-testing-signed-in") {
            PreviewTimelineReader(
                mode: previewMode,
                rangeLibrary: arguments.contains("-ui-testing-range-library")
            )
        } else {
            nil
        }
        let photosReader: any TimelineReading = if let previewReader {
            previewReader
        } else {
            timeline
        }
        let videosReader: any VideoReading = if let previewReader {
            previewReader
        } else {
            timeline
        }
        assetDetails = if let previewReader {
            previewReader
        } else {
            persistentAssetDetails
        }
        albums = if previewReader != nil {
            PreviewAlbumReader()
        } else {
            timeline
        }
        photos = PhotosTimelineStore(
            reader: photosReader,
            sceneSource: previewReader == nil ? timeline : nil,
            persistentRefreshPolicy: .acceptedIndexPublication
        )
        videos = PhotosTimelineStore(
            reader: VideoTimelineReader(source: videosReader),
            persistentRefreshPolicy: .acceptedIndexPublication
        )
        self.service = service
        self.sessionStore = sessionStore
        self.profileStore = profileStore
        self.endpointNormalizer = endpointNormalizer
        self.networkMonitoringEnabled = networkMonitoringEnabled
        self.pathChangeDebounce = pathChangeDebounce
        photos.openingHistoryRequested = { [weak self] in
            await self?.requestOpeningPhotosHistory()
        }
        videos.openingHistoryRequested = { [weak self] in
            await self?.requestOpeningPhotosHistory()
        }
        libraryIndex.acceptedBootstrapDidChange = { [weak self] bootstrap in
            guard let self else { return }
            photos.bootstrap(bootstrap.photos)
            videos.bootstrap(bootstrap.videos)
            let isReachable = routeStatus == .connected
            photos.routeDidChange(isReachable: isReachable)
            videos.routeDidChange(isReachable: isReachable)
        }
        libraryIndex.acceptedGroupedCatalogsDidChange = { [weak self] bootstrap in
            guard let self else { return }
            photos.promoteBootstrapGroupedCatalogs(bootstrap.photos)
            videos.promoteBootstrapGroupedCatalogs(bootstrap.videos)
        }
        // 真正接受索引与AppShell revision桥接均存在后，才允许元数据页发出日期定向刷新需求。
        media.management.metadataDateRefreshAvailable = true
    }

    func start() async {
        await prepareSession(inBackground: false)
        guard !Task.isCancelled else { return }
        if let foregroundPreparationTask {
            await foregroundPreparationTask.value
            return
        }
        if !foregroundResourcesReady, case let .signedIn(session) = state {
            let generation = preparationGeneration
            media.beginStartupTrace(at: .now)
            let task = Task {
                await persistentAssetDetails.configure(session: session)
                guard preparationIsCurrent(generation), case let .signedIn(current) = state, current == session else { return }
                media.configure(session: session, activeEndpoint: activeRoute?.endpoint)
                await bootstrapLocalLibrary(session: session, showOpeningWindow: true)
                guard preparationIsCurrent(generation), case let .signedIn(updated) = state, updated == session else { return }
                locations.configure(scope: MediaAccountScope(session: session))
                locations.configureMap(session: session, endpoint: activeRoute?.endpoint)
                foregroundResourcesReady = true
            }
            foregroundPreparationTask = task
            await task.value
            guard generation == preparationGeneration, !Task.isCancelled else { return }
            foregroundPreparationTask = nil
        }
        startNetworkMonitoring()
    }

    private func prepareSession(inBackground: Bool) async {
        guard !Task.isCancelled else { return }
        if let preparationTask {
            await preparationTask.value
            if !Task.isCancelled, preparationTask.isCancelled, !didPrepareSession {
                await prepareSession(inBackground: inBackground)
            }
            return
        }
        guard !didPrepareSession else { return }
        let generation = preparationGeneration
        let task = Task { await restoreSession(inBackground: inBackground, generation: generation) }
        preparationTask = task
        await task.value
        guard generation == preparationGeneration else { return }
        preparationTask = nil
        if !task.isCancelled, case .loading = state {
            return
        }
        didPrepareSession = !task.isCancelled
    }

    private func preparationIsCurrent(_ generation: Int) -> Bool {
        generation == preparationGeneration && !Task.isCancelled
    }

    private func restoreSession(inBackground: Bool, generation: Int, selectedSession: AccountSession? = nil) async {
        let startupStartedAt = Date()
        if !inBackground {
            media.beginStartupTrace(at: startupStartedAt)
        }
        if inBackground {
            Self.startupLogger.info("Background session preparation started")
        } else {
            Self.startupLogger.info("App session startup started")
        }
        if ProcessInfo.processInfo.arguments.contains("-ui-testing-signed-in") {
            let session = AccountSession.fixture
            await persistentAssetDetails.configure(session: session)
            locations.configure(scope: MediaAccountScope(session: session))
            media.configure(session: session, activeEndpoint: session.apiURL)
            if await configureTimelines(session: session, endpoint: session.apiURL) {
                photos.routeDidChange(isReachable: true)
                videos.routeDidChange(isReachable: true)
            }
            await photos.load()
            guard preparationIsCurrent(generation) else { return }
            state = .signedIn(session)
            foregroundResourcesReady = true
            return
        }
        if ProcessInfo.processInfo.arguments.contains("-ui-testing-signed-out") {
            state = .signedOut
            return
        }

        do {
            let restoredSession: AccountSession? = if let selectedSession {
                selectedSession
            } else {
                try await sessionStore.load()
            }
            guard preparationIsCurrent(generation) else { return }
            await refreshSavedAccounts()
            guard preparationIsCurrent(generation) else { return }
            guard let session = restoredSession else {
                state = .signedOut
                return
            }
            Self.startupLogger.info(
                "Account session restored elapsedMs=\(Self.elapsedMilliseconds(since: startupStartedAt))"
            )
            await rememberAccountIdentity(session)
            guard preparationIsCurrent(generation) else { return }
            let profile = await profileStore.load(for: MediaAccountScope(session: session))
            guard preparationIsCurrent(generation) else { return }
            connectionProfile = profile
            Self.startupLogger.info(
                "Connection profile restored elapsedMs=\(Self.elapsedMilliseconds(since: startupStartedAt))"
            )
            isRestoringSession = true
            defer {
                if generation == preparationGeneration {
                    isRestoringSession = false
                }
            }
            if !inBackground {
                await persistentAssetDetails.configure(session: session)
                guard preparationIsCurrent(generation) else { return }
                media.configure(session: session, activeEndpoint: nil)
                Self.startupLogger.info(
                    "Media pipeline configured elapsedMs=\(Self.elapsedMilliseconds(since: startupStartedAt))"
                )
            }
            await configureTimelines(session: session, endpoint: nil)
            guard preparationIsCurrent(generation) else { return }
            Self.startupLogger.info(
                "Timeline repository configured elapsedMs=\(Self.elapsedMilliseconds(since: startupStartedAt))"
            )
            state = .signedIn(session)
            Self.startupLogger.info(
                "Signed-in shell state published elapsedMs=\(Self.elapsedMilliseconds(since: startupStartedAt))"
            )
            if inBackground {
                try await libraryIndex.restoreBackgroundState(session: session, includeCacheState: backgroundSyncKind != .refresh)
                Self.startupLogger.info("Background sync state restored")
            } else {
                let bootstrap = Task { @MainActor in
                    guard preparationIsCurrent(generation), case let .signedIn(current) = state, current == session else { return }
                    await bootstrapLocalLibrary(session: session, showOpeningWindow: true)
                    guard preparationIsCurrent(generation), case let .signedIn(current) = state, current == session else { return }
                    // Places configuration shares the SQLite actor with the cached timeline.
                    locations.configure(scope: MediaAccountScope(session: session))
                    locations.configureMap(session: session, endpoint: activeRoute?.endpoint)
                    foregroundResourcesReady = true
                    Self.startupLogger.info(
                        "Local library bootstrap published elapsedMs=\(Self.elapsedMilliseconds(since: startupStartedAt))"
                    )
                }
                // Validation may use the network while local data is restored.
                // Outcome application waits on this existing owned task below.
                foregroundPreparationTask = bootstrap
                defer {
                    bootstrap.cancel()
                    if generation == preparationGeneration {
                        foregroundPreparationTask = nil
                    }
                }
                await reevaluateRoute(trigger: .startup)
                await bootstrap.value
            }
            guard preparationIsCurrent(generation) else { return }
        } catch SessionStoreError.corruptPayload {
            guard preparationIsCurrent(generation) else { return }
            try? await sessionStore.delete()
            guard preparationIsCurrent(generation) else { return }
            activeRoute = nil
            routeStatus = .waitingForNetwork
            state = .signedOut
        } catch {
            guard preparationIsCurrent(generation) else { return }
            // A locked Keychain or unavailable protected store must be retryable
            // when the user next opens the app; keep its saved credentials.
            state = inBackground ? .loading : .failed(message: Self.message(for: error), server: nil)
        }
    }

    func connect(address: String) async {
        guard !isChangingAccount else { return }
        invalidatePreparation()
        let generation = preparationGeneration
        state = .checking
        do {
            let server = try await service.connect(to: address)
            guard preparationIsCurrent(generation) else { return }
            guard server.isInitialized, server.isOnboarded else {
                state = .failed(message: "This Immich server has not completed setup yet.", server: nil)
                return
            }
            guard !server.maintenanceMode else {
                state = .failed(message: "This Immich server is currently in maintenance mode.", server: nil)
                return
            }
            if let message = ServerCompatibility.rejectionMessage(for: server.version) {
                state = .failed(message: message, server: nil)
                return
            }
            state = .credentials(server)
        } catch {
            guard preparationIsCurrent(generation) else { return }
            state = .failed(message: Self.message(for: error), server: nil)
        }
    }

    func signIn(email: String, password: String, server: ServerDetails) async {
        guard !isChangingAccount else { return }
        invalidatePreparation()
        let generation = preparationGeneration
        routeGeneration += 1
        pendingPathChangeTask?.cancel()
        pendingPathChangeTask = nil
        connectionProfile = .init()
        activeRoute = nil
        routeStatus = .waitingForNetwork
        validatedNetworkPathSignature = nil
        libraryIndex.clearSession()
        state = .signingIn(server)
        do {
            let authenticated = try await service.signIn(email: email, password: password, server: server)
            guard preparationIsCurrent(generation) else { return }
            var session = try await libraryIndexStore.sessionReusingRetainedAccount(authenticated)
            if let registry = sessionStore as? any SavedSessionStoring {
                session = try await session.reusingSavedIdentity(from: registry.savedSessions())
            }
            guard preparationIsCurrent(generation) else { return }
            try await libraryIndexStore.recordVerifiedEndpoint(session.apiURL, session: session)
            guard preparationIsCurrent(generation) else { return }
            await rememberAccountIdentity(session)
            guard preparationIsCurrent(generation) else { return }
            let profile = await profileStore.load(for: MediaAccountScope(session: session))
            guard preparationIsCurrent(generation) else { return }
            try await sessionStore.save(session)
            guard preparationIsCurrent(generation) else { return }
            routeGeneration += 1
            connectionProfile = profile
            activeRoute = profile.usingLoginEndpointIfNeeded(session.apiURL).route(matching: session.apiURL)
                ?? .init(kind: .fallback, endpoint: session.apiURL)
            routeStatus = .connected
            validatedNetworkPathSignature = lastNetworkPathSignature
            await persistentAssetDetails.configure(session: session)
            guard preparationIsCurrent(generation) else { return }
            media.configure(session: session, activeEndpoint: session.apiURL)
            let routeChanged = await configureTimelines(
                session: session,
                endpoint: session.apiURL
            )
            guard preparationIsCurrent(generation) else { return }
            await bootstrapLocalLibrary(session: session)
            guard preparationIsCurrent(generation) else { return }
            locations.configure(scope: MediaAccountScope(session: session))
            locations.configureMap(session: session, endpoint: activeRoute?.endpoint)
            foregroundResourcesReady = true
            if routeChanged {
                photos.routeDidChange(isReachable: true)
                videos.routeDidChange(isReachable: true)
            }
            let routeKind = activeRoute?.kind.rawValue ?? "primary"
            Self.routeLogger.info("Authenticated login endpoint \(session.apiURL.absoluteString, privacy: .public) kind=\(routeKind, privacy: .public)")
            state = .signedIn(session)
            returnAccount = nil
            await refreshSavedAccounts()
            guard preparationIsCurrent(generation) else { return }
            automaticSyncAllowed = isAppInForeground || backgroundSyncID != nil
            startLibraryIndexing(session: session)
        } catch {
            guard preparationIsCurrent(generation) else { return }
            state = .failed(message: Self.message(for: error), server: server)
        }
    }

    func signOut(deleteLocalData: Bool = false) async {
        guard !isChangingAccount else { return }
        isChangingAccount = true
        defer { isChangingAccount = false }
        await finishSignOut(deleteLocalData: deleteLocalData)
    }

    private func finishSignOut(deleteLocalData: Bool = false) async {
        let departingSession: AccountSession? = if case let .signedIn(session) = state {
            session
        } else {
            nil
        }
        state = .signingOut
        let generation = await detachAccountRuntime(deleteLocalData: deleteLocalData)
        guard preparationIsCurrent(generation) else { return }
        do {
            if let departingSession, let registry = sessionStore as? any SavedSessionStoring {
                try await registry.deleteSaved(namespace: MediaAccountScope(session: departingSession).cacheNamespace)
            } else {
                try await sessionStore.delete()
            }
        } catch {
            // Retain a retry path if protected storage is unavailable.
            state = .failed(message: Self.message(for: error), server: nil)
            return
        }
        guard preparationIsCurrent(generation) else { return }
        if let departingSession {
            await service.signOut(departingSession)
        }
        guard preparationIsCurrent(generation) else { return }
        returnAccount = nil
        state = .signedOut
        await refreshSavedAccounts()
    }

    /// Stop all readers and transfer ownership without revoking credentials.
    private func detachAccountRuntime(deleteLocalData: Bool = false) async -> Int {
        backgroundSyncInvalidated?()
        invalidatePreparation()
        let generation = preparationGeneration
        automaticSyncAllowed = false
        routeGeneration += 1
        pendingPathChangeTask?.cancel()
        pendingPathChangeTask = nil
        backgroundSyncID = nil
        backgroundSyncKind = nil
        activeRoute = nil
        routeStatus = .waitingForNetwork
        validatedNetworkPathSignature = nil
        connectionProfile = .init()
        backupNetworkPathEvent = nil
        backupNetworkPathEventScope = nil
        libraryIndex.suspend()
        locations.reset()
        media.clearAll()
        photos.reset()
        videos.reset()
        await libraryTransfers?.invalidate()
        guard generation == preparationGeneration else { return generation }
        if deleteLocalData {
            await libraryIndex.deleteCurrentAccountData()
            guard generation == preparationGeneration else { return generation }
        }
        libraryIndex.clearSession()
        await persistentAssetDetails.clearSession()
        guard generation == preparationGeneration else { return generation }
        await timeline.clear()
        guard generation == preparationGeneration else { return generation }
        await librarySyncSource.clear()
        return generation
    }

    func refreshSavedAccounts() async {
        guard let registry = sessionStore as? any SavedSessionStoring else { return }
        let generation = preparationGeneration
        do {
            let accounts = try await registry.savedSessions()
            guard generation == preparationGeneration else { return }
            savedAccounts = accounts
        } catch {
            guard generation == preparationGeneration else { return }
            accountActionError = Self.message(for: error)
        }
    }

    private func rememberAccountIdentity(_ session: AccountSession) async {
        do {
            try await libraryIndexStore.recordAccountIdentity(session)
        } catch {
            Self.routeLogger.error("Could not save account display metadata: \(Self.message(for: error), privacy: .public)")
        }
    }

    func switchAccount(namespace: String) async {
        guard !isChangingAccount, let registry = sessionStore as? any SavedSessionStoring else { return }
        if case let .signedIn(current) = state, MediaAccountScope(session: current).cacheNamespace == namespace {
            return
        }
        isChangingAccount = true
        accountActionError = nil
        isPreparingAccountSelection = true
        defer {
            isChangingAccount = false
            isPreparingAccountSelection = false
        }
        routeGeneration += 1
        pendingPathChangeTask?.cancel()
        pendingPathChangeTask = nil
        do {
            guard let session = try await registry.loadSaved(namespace: namespace) else {
                throw SessionStoreError.unavailable(message: "This account needs to sign in again.")
            }
            // Pin credentials and persist ownership before disturbing the current
            // library. No server logout occurs when switching accounts.
            try await sessionStore.save(session)
            isPreparingAccountSelection = false
            state = .loading
            let generation = await detachAccountRuntime()
            guard preparationIsCurrent(generation) else { return }
            returnAccount = nil
            automaticSyncAllowed = isAppInForeground
            await restoreSession(inBackground: false, generation: generation, selectedSession: session)
        } catch {
            accountActionError = Self.message(for: error)
        }
    }

    func addAccount() async {
        guard !isChangingAccount, case let .signedIn(session) = state else { return }
        isChangingAccount = true
        defer { isChangingAccount = false }
        returnAccount = session
        state = .loading
        let generation = await detachAccountRuntime()
        guard preparationIsCurrent(generation) else { return }
        state = .signedOut
    }

    func cancelAddingAccount() async {
        guard let session = returnAccount, !isChangingAccount else { return }
        await switchAccount(namespace: MediaAccountScope(session: session).cacheNamespace)
    }

    func signInToStoredAccount(serverIdentity: String) async {
        if case .signedIn = state {
            await addAccount()
        }
        guard !isChangingAccount else { return }
        await connect(address: serverIdentity)
    }

    func resetOnboarding() {
        invalidatePreparation()
        state = .signedOut
    }

    func retryCredentials(for server: ServerDetails) {
        state = .credentials(server)
    }

    func saveConnectionProfile(_ draft: ConnectionProfileDraft) async -> ConnectionProfileSaveResult {
        guard case let .signedIn(session) = state else {
            return .rejected(failures: draft.addresses.map {
                .init(address: $0, message: "No signed-in session is available.")
            })
        }
        let generation = preparationGeneration
        let scope = MediaAccountScope(session: session)
        let profile: ConnectionProfile
        do {
            profile = try normalizedProfile(from: draft)
        } catch let failure as EndpointValidationFailureError {
            return .rejected(failures: [failure.failure])
        } catch {
            return .rejected(failures: [
                .init(address: "", message: Self.message(for: error)),
            ])
        }
        guard !profile.endpoints.isEmpty else {
            return .rejected(failures: [])
        }
        do {
            try await profileStore.save(profile, for: scope)
        } catch {
            return .rejected(failures: [
                .init(address: "", message: "The connection profile could not be saved."),
            ])
        }

        guard preparationIsCurrent(generation), case let .signedIn(current) = state,
              MediaAccountScope(session: current) == scope else { return .saved(profile: profile) }
        routeGeneration += 1
        connectionProfile = profile
        if let currentEndpoint = activeRoute?.endpoint,
           let configuredRoute = profile.route(matching: currentEndpoint)
        {
            activeRoute = configuredRoute
        }
        await reevaluateRoute(trigger: .profileSave)
        if case let .signedIn(session) = state, routeStatus == .connected, let route = activeRoute,
           connectionProfile == profile, let selected = profile.endpoints.firstIndex(of: route.endpoint)
        {
            // Earlier candidates and the chosen route were already checked.
            for endpoint in profile.endpoints.dropFirst(selected + 1) {
                let result = await service.validateRoute(endpoint: endpoint, session: session)
                guard !Task.isCancelled, case let .signedIn(current) = state, current == session,
                      connectionProfile == profile else { return .saved(profile: profile) }
                if result.isReachable {
                    try? await libraryIndexStore.recordVerifiedEndpoint(endpoint, session: session)
                }
            }
        }
        return .saved(profile: profile)
    }

    private func reevaluateRoute(trigger: RouteEvaluationTrigger, startIndex: Bool = true) async {
        guard !isPreparingAccountSelection, automaticSyncAllowed, !Task.isCancelled, case let .signedIn(session) = state else { return }
        let pathSignature = lastNetworkPathSignature
        let backupEvent = backupNetworkPathEvent
        await routeEvaluationGate.submit { [weak self] in
            await self?.performRouteEvaluation(trigger: trigger, startIndex: startIndex)
        }
        if automaticSyncAllowed, !Task.isCancelled, routeStatus == .connected, pathSignature == lastNetworkPathSignature,
           case let .signedIn(current) = state, current == session
        {
            validatedNetworkPathSignature = pathSignature
            // 原路径事件在前台真实验证后只交付同一token；保留同endpoint也必须通知，后台变化等前台重新验证才交付。
            if isAppInForeground, pathSignature?.status == "satisfied", let backupEvent, backupEvent == backupNetworkPathEvent,
               backupNetworkPathEventScope == MediaAccountScope(session: session),
               let route = activeRoute, media.management.client?.apiURL == route.endpoint
            {
                media.photoBackups.networkRouteValidated(using: media.management, scope: media.scope, eventID: backupEvent)
            }
        }
        if routeStatus == .connected {
            cancelRouteRecovery()
        } else {
            scheduleRouteRecovery()
        }
    }

    /// 网络已恢复但服务稍后才可达时，前台串行退避重检；不扫描或修改备份任务。
    private func scheduleRouteRecovery() {
        guard networkMonitoringEnabled, routeRecoveryTask == nil, isAppInForeground, automaticSyncAllowed,
              !isPreparingAccountSelection, lastNetworkPathSignature?.status == "satisfied",
              routeStatus != .connected, case let .signedIn(session) = state else { return }
        let owner = preparationGeneration, id = UUID()
        routeRecoveryID = id
        routeRecoveryTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if routeRecoveryID == id {
                    routeRecoveryTask = nil; routeRecoveryID = nil
                }
            }
            var delay = 5
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
                guard routeRecoveryID == id, preparationGeneration == owner, isAppInForeground, automaticSyncAllowed,
                      !isPreparingAccountSelection, lastNetworkPathSignature?.status == "satisfied",
                      case let .signedIn(current) = state, current == session else { return }
                if routeStatus == .connected {
                    return
                }
                await reevaluateRoute(trigger: .recovery)
                if routeStatus == .connected {
                    return
                }
                delay = min(delay * 2, 30)
            }
        }
    }

    private func cancelRouteRecovery() {
        routeRecoveryID = nil
        routeRecoveryTask?.cancel()
        routeRecoveryTask = nil
    }

    private func performRouteEvaluation(trigger: RouteEvaluationTrigger, startIndex: Bool) async {
        guard !isPreparingAccountSelection, automaticSyncAllowed, case let .signedIn(session) = state else { return }
        routeGeneration += 1
        let evaluation = routeGeneration
        routeStatus = .checking
        Self.routeLogger.info(
            "Evaluating saved connection routes trigger=\(trigger.rawValue, privacy: .public)"
        )

        let outcome = await Self.evaluateRoutes(
            profile: connectionProfile.usingLoginEndpointIfNeeded(session.apiURL),
            session: session,
            service: service
        )
        guard evaluation == routeGeneration, !Task.isCancelled else { return }
        if let foregroundPreparationTask {
            if !foregroundResourcesReady {
                Self.startupLogger.debug("Route validation finished; waiting for local bootstrap before activation")
            }
            await foregroundPreparationTask.value
        }
        guard evaluation == routeGeneration, !Task.isCancelled, automaticSyncAllowed,
              case let .signedIn(current) = state, current == session else { return }
        guard let route = outcome.route else {
            guard evaluation == routeGeneration else { return }
            if !outcome.validationResults.isEmpty,
               outcome.validationResults.allSatisfy(\.isSessionRejected)
            {
                await invalidateSession(session, evaluation: evaluation)
                return
            }
            routeStatus = hasReceivedNetworkPath ? .unavailable : .waitingForNetwork
            if let activeRoute {
                Self.routeLogger.error(
                    "No candidate validated; retaining current \(activeRoute.kind.rawValue, privacy: .public) endpoint \(activeRoute.endpoint.absoluteString, privacy: .public)"
                )
            } else {
                Self.routeLogger.error("No saved connection route is currently reachable")
            }
            return
        }
        guard evaluation == routeGeneration else { return }
        if activeRoute == route {
            routeStatus = .connected
            locations.configureMap(session: session, endpoint: route.endpoint)
            try? await libraryIndexStore.recordVerifiedEndpoint(route.endpoint, session: session)
            Self.routeLogger.info(
                "Retained active \(route.kind.rawValue, privacy: .public) endpoint \(route.endpoint.absoluteString, privacy: .public)"
            )
            return
        }
        do {
            try await service.activateRoute(endpoint: route.endpoint, session: session)
            guard evaluation == routeGeneration else { return }
            activeRoute = route
            routeStatus = .connected
            try? await libraryIndexStore.recordVerifiedEndpoint(route.endpoint, session: session)
            guard evaluation == routeGeneration else { return }
            media.updateRoute(route.endpoint)
            if await updateTimelineRoutes(route.endpoint, session: session) {
                photos.routeDidChange(isReachable: true)
                videos.routeDidChange(isReachable: true)
            }
            if startIndex {
                startLibraryIndexing(session: session)
            }
            Self.routeLogger.info(
                "Activated \(route.kind.rawValue, privacy: .public) endpoint \(route.endpoint.absoluteString, privacy: .public)"
            )
        } catch {
            guard evaluation == routeGeneration else { return }
            routeStatus = hasReceivedNetworkPath ? .unavailable : .waitingForNetwork
            Self.routeLogger.error(
                "Could not activate \(route.endpoint.absoluteString, privacy: .public): \(Self.message(for: error), privacy: .public)"
            )
        }
    }

    private func startNetworkMonitoring() {
        guard networkMonitoringEnabled, !isMonitoringNetwork else { return }
        isMonitoringNetwork = true
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let signature = NetworkPathSignature(path)
            Task { @MainActor [weak self] in
                await self?.handleNetworkPathChange(signature)
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "Remmich.NetworkPath"))
    }

    /// usesWiFi/isSatisfied只提供现有路径处理器的合成输入；默认保持原测试调用，生产始终由同一NWPathMonitor提供真实路径。
    func handleNetworkPathChange(usesWiFi: Bool, isSatisfied: Bool = true) async {
        await handleNetworkPathChange(.test(usesWiFi: usesWiFi, isSatisfied: isSatisfied))
    }

    private func handleNetworkPathChange(_ signature: NetworkPathSignature) async {
        let isFirstCallback = !hasReceivedNetworkPath
        guard lastNetworkPathSignature != signature else { return }
        cancelRouteRecovery()
        lastNetworkPathSignature = signature
        hasReceivedNetworkPath = true
        media.exports.networkAvailabilityChanged(available: signature.status == "satisfied")
        media.videoNetworkPathChanged(unmeteredWiFi: signature.status == "satisfied" && signature.usesWiFi
            && !signature.usesOther && !signature.isExpensive && !signature.isConstrained)
        // NWPathMonitor always delivers one callback immediately on `.start()`, whether or not
        // anything changed. Discarding that noise avoids redundantly revalidating a route that
        // just connected a moment earlier (e.g., right after a fresh login). Saved-session
        // restoration also performs its own evaluation, so the initial path snapshot must not
        // restart it. Outside those cases, an unresolved route still needs this first nudge.
        if isFirstCallback, isRestoringSession || routeStatus == .connected {
            if routeStatus == .connected {
                validatedNetworkPathSignature = signature
            }
            return
        }
        // 已连接/恢复期首次噪声已在上方过滤；其余路径变化或未解析路由唤醒沿原gate验证，不创建第二监视器。
        backupNetworkPathEvent = UUID()
        if case let .signedIn(session) = state {
            backupNetworkPathEventScope = MediaAccountScope(session: session)
        } else {
            backupNetworkPathEventScope = nil
        }
        // An interface actually transitioning (Wi-Fi associating, a VPN/proxy tunnel
        // re-establishing, link-quality assessment) fires a burst of raw path callbacks, not
        // one clean event. Cancel-and-replace correctly stops a stale evaluation from ever
        // writing wrong state, but on its own it doesn't guarantee any evaluation survives long
        // enough to finish if callbacks keep arriving faster than one round trip — the app can
        // livelock, restarting forever instead of converging. Debouncing collapses a burst into
        // exactly one evaluation of the settled state, the same way `RouteEvaluationGate`
        // collapses overlapping triggers into one *task* — this collapses the triggers before
        // they ever become tasks.
        pendingPathChangeTask?.cancel()
        let task = Task { [weak self, pathChangeDebounce] in
            try? await Task.sleep(for: pathChangeDebounce)
            guard !Task.isCancelled, let self else { return }
            if isFirstCallback, isRestoringSession || routeStatus == .connected {
                return
            }
            await reevaluateRoute(trigger: .networkPath)
        }
        pendingPathChangeTask = task
        await task.value
    }

    private nonisolated static func validateRoute(
        _ endpoint: URL,
        session: AccountSession,
        service: any RouteValidating
    ) async -> RouteValidationResult {
        let result = await service.validateRoute(endpoint: endpoint, session: session)
        switch result {
        case .reachable:
            routeLogger.info("Validated endpoint \(endpoint.absoluteString, privacy: .public)")
        case let .failed(message, kind):
            routeLogger.error(
                "Rejected endpoint \(endpoint.absoluteString, privacy: .public) [\(String(describing: kind), privacy: .public)]: \(message, privacy: .public)"
            )
        }
        return result
    }

    /// Runs the complete candidate loop away from the UI actor. Keeping only the final state
    /// publication in `AppSessionController` prevents a slow DNS/route timeout from starving
    /// native tab selection and other main-run-loop work.
    private nonisolated static func evaluateRoutes(
        profile: ConnectionProfile,
        session: AccountSession,
        service: any RouteValidating
    ) async -> RouteEvaluationOutcome {
        let audit = RouteValidationAudit()
        let coordinator = NetworkRouteCoordinator { endpoint in
            let result = await validateRoute(endpoint, session: session, service: service)
            await audit.record(result)
            return result.isReachable
        }
        let route = await coordinator.evaluate(profile)
        return await RouteEvaluationOutcome(
            route: route,
            validationResults: audit.results
        )
    }

    private func normalizedProfile(from draft: ConnectionProfileDraft) throws -> ConnectionProfile {
        let primaryAddress = draft.primaryAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallbackAddresses = draft.fallbackAddresses
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let primaryEndpoint: URL? = if primaryAddress.isEmpty {
            nil
        } else {
            try normalize(primaryAddress)
        }
        var seen = Set<URL>()
        let fallbackEndpoints = try fallbackAddresses.compactMap { address -> URL? in
            let endpoint = try normalize(address)
            return seen.insert(endpoint).inserted ? endpoint : nil
        }
        return ConnectionProfile(
            primaryEndpoint: primaryEndpoint,
            fallbackEndpoints: fallbackEndpoints
        )
    }

    private func normalize(_ address: String) throws -> URL {
        do {
            return try endpointNormalizer.normalizeEndpoint(address)
        } catch {
            throw EndpointValidationFailureError(failure: .init(
                address: address,
                message: Self.message(for: error)
            ))
        }
    }

    private func invalidateSession(_: AccountSession, evaluation: Int) async {
        guard evaluation == routeGeneration else { return }
        await finishSignOut()
        accountActionError = "This account’s session has expired. Sign in again to reconnect."
    }

    func handleMemoryPressure() {
        media.handleMemoryPressure()
    }

    @discardableResult
    private func configureTimelines(session: AccountSession, endpoint: URL?) async -> Bool {
        let generation = preparationGeneration
        let changed = await timeline.configure(session: session, activeEndpoint: endpoint, collectionStore: libraryIndexStore)
        guard preparationIsCurrent(generation) else { return false }
        locations.configureMap(session: session, endpoint: endpoint)
        await librarySyncSource.configure(session: session, activeEndpoint: endpoint)
        guard preparationIsCurrent(generation) else { return false }
        if let endpoint {
            await libraryTransfers?.setExecutionMode(isAppInForeground ? .foreground : .background)
            guard preparationIsCurrent(generation) else { return false }
            do { try await libraryTransfers?.configure(session: session, endpoint: endpoint, cacheAllowed: LibraryCacheResourceConditions.current.waitReason == nil) }
            catch { Self.routeLogger.error("Library transfer configuration could not be persisted") }
        }
        guard preparationIsCurrent(generation) else { return false }
        timelineEndpoint = endpoint
        return changed
    }

    private func updateTimelineRoutes(_ endpoint: URL, session: AccountSession) async -> Bool {
        let generation = preparationGeneration
        let changed = await timeline.updateRoute(endpoint)
        guard preparationIsCurrent(generation) else { return false }
        locations.configureMap(session: session, endpoint: endpoint)
        await librarySyncSource.updateRoute(endpoint)
        guard preparationIsCurrent(generation) else { return false }
        await libraryTransfers?.setExecutionMode(isAppInForeground ? .foreground : .background)
        guard preparationIsCurrent(generation) else { return false }
        do { try await libraryTransfers?.configure(session: session, endpoint: endpoint, cacheAllowed: LibraryCacheResourceConditions.current.waitReason == nil) }
        catch { Self.routeLogger.error("Library transfer route could not be persisted") }
        guard preparationIsCurrent(generation) else { return false }
        timelineEndpoint = endpoint
        return changed
    }

    func handleBackgroundTransition() {
        cancelRouteRecovery()
        isAppInForeground = false
        if let transfers = libraryTransfers {
            let handoff = LibraryTransferEventCompletion(protectExecution: true) {}
            Task { @MainActor [weak self] in
                defer { handoff.finish() }
                guard let self, !isAppInForeground else { return }
                await transfers.setExecutionMode(.background)
            }
        }
        if backgroundSyncID == nil {
            automaticSyncAllowed = false
            routeGeneration += 1
            libraryIndex.suspend()
        } else if backgroundSyncKind == .refresh {
            libraryIndex.setBackgroundRefreshOnly(true)
        }
        media.handleBackgroundTransition()
    }

    func handleForegroundTransition() async {
        let needsSessionPreparation = !didPrepareSession
        let context = LibraryTransferQueue.diagnosticContext()
        Self.routeLogger.info("App entered foreground; \(context, privacy: .public)")
        isAppInForeground = true
        automaticSyncAllowed = true
        libraryIndex.setBackgroundRefreshOnly(false)
        await start()
        // Determine whether there is an authenticated owner before waiting for
        // native transfer restoration. Signed-out startup has no work to hand off.
        guard isAppInForeground, !Task.isCancelled, case .signedIn = state else { return }
        await libraryTransfers?.setExecutionMode(.foreground)
        guard isAppInForeground, !Task.isCancelled, case .signedIn = state else { return }
        // Foreground startup already authenticates its route. A callback joining
        // it must not validate again; headless startup without a route still must.
        if !isRestoringSession, !(needsSessionPreparation && routeStatus == .connected) {
            await reevaluateRoute(trigger: .foreground)
        }
        if photosForegroundRetryEnabled {
            photos.foregrounded()
        }
        if case let .signedIn(session) = state, routeStatus == .connected {
            startLibraryIndexing(session: session)
        }
        media.handleForegroundTransition()
    }

    private func startLibraryIndexing(session: AccountSession) {
        guard automaticSyncAllowed,
              !ProcessInfo.processInfo.arguments.contains("-ui-testing-signed-in") else { return }
        libraryIndex.start(session: session, endpoint: activeRoute?.endpoint ?? session.apiURL, automatic: true)
    }

    /// id/kind为原调度器持有的系统租约；恢复认证路由后串行执行已同意备份及原索引，返回本轮合并结果。
    /// 到期由调度器取消父Task并调用endBackgroundSync，备份等待实际Worker退役，不改变用户开关。
    func performBackgroundSync(id: UUID, kind: LibraryBackgroundSyncKind = .processing) async -> Bool {
        guard !Task.isCancelled, backgroundSyncID == nil else { return false }
        backgroundSyncID = id
        backgroundSyncKind = kind
        libraryIndex.setBackgroundRefreshOnly(kind == .refresh)
        automaticSyncAllowed = true
        await prepareSession(inBackground: true)
        guard backgroundSyncID == id, !Task.isCancelled,
              case let .signedIn(session) = state else { return false }
        await reevaluateRoute(trigger: .background)
        guard backgroundSyncID == id, !Task.isCancelled, routeStatus == .connected else { return false }
        // 同一processing租约先执行当前账号已同意的备份，再继续原索引；不伪装成前台或创建第二个系统owner。
        let backupSucceeded = kind == .processing ? await performBackgroundPhotoBackup() : true
        guard backgroundSyncID == id, !Task.isCancelled, routeStatus == .connected else { return false }
        startLibraryIndexing(session: session)
        let indexed = await libraryIndex.finishBackgroundSync(kind: kind)
        return indexed && backupSucceeded
    }

    /// 同一processing租约先等待原上传完全退役，再await独立已同意的相簿组织，不嵌套RunCoordinator。
    /// 返回两者合并结果；无后台备份同意无需执行，不能由前台/相簿规则推断系统授权。
    private func performBackgroundPhotoBackup() async -> Bool {
        let backup = media.photoBackups
        let manager = media.management
        guard !Task.isCancelled, let leaseID = backgroundSyncID, backgroundSyncKind == .processing,
              case let .signedIn(session) = state, routeStatus == .connected, let route = activeRoute,
              validatedNetworkPathSignature == lastNetworkPathSignature else { return false }
        let endpoint = route.endpoint, routeEpoch = routeGeneration, path = validatedNetworkPathSignature
        // headless恢复刻意不创建Media pipeline；仅给原管理通道绑定刚验证的账号/路由，不能依赖前台configure曾运行。
        manager.configure(session: session, endpoint: endpoint)
        guard !backup.running, !manager.busy else { return !backup.backgroundAutomaticEnabled }
        guard let scope = manager.backupScope else { return false }
        let generation = manager.generation
        // 闭包固定本次已验证路由及processing owner；同地址重验证、换号或新网络路径也不能沿用旧租约。
        let validateContext: @MainActor () throws -> Void = {
            try Task.checkCancellation()
            guard self.backgroundSyncID == leaseID, self.backgroundSyncKind == .processing,
                  manager.generation == generation, manager.backupScope == scope, manager.client?.apiURL == endpoint,
                  self.routeStatus == .connected, self.activeRoute == route, self.routeGeneration == routeEpoch,
                  self.validatedNetworkPathSignature == path, self.lastNetworkPathSignature == path,
                  case let .signedIn(current) = self.state, current == session else { throw CancellationError() }
        }
        let validateLease: @MainActor () throws -> Void = {
            try validateContext()
            guard backup.backgroundAutomaticEnabled else { throw CancellationError() }
        }
        do {
            try validateContext()
            guard try await backup.refreshBackgroundConsent(using: manager) else { return true }
            try validateLease()
            await backup.load(using: manager)
            try validateLease()
            guard let operation = backup.runSystemBackground(using: manager) else { return false }
            await withTaskCancellationHandler {
                await operation.value
            } onCancel: {
                operation.cancel()
            }
            // operation.value已包含Worker/manager及唯一Coordinator退出；只有确认的上传周期才接组织。
            try validateLease()
            guard backup.backgroundLastResult == true, try await backup.refreshBackgroundConsent(using: manager) else { return false }
            try validateLease()
            return try await PhotoBackupAlbumAutomation.performBackground(backup: backup, using: manager, scope: scope,
                                                                          validateLease: validateLease)
        } catch { return false }
    }

    func performTransferReconciliation(id: UUID, delivery: LibraryTransferDelivery) async -> Bool {
        guard !Task.isCancelled, backgroundSyncID == nil else { return false }
        backgroundSyncID = id
        backgroundSyncKind = .processing
        libraryIndex.setBackgroundRefreshOnly(false)
        automaticSyncAllowed = true
        await prepareSession(inBackground: true)
        guard backgroundSyncID == id, !Task.isCancelled,
              case let .signedIn(session) = state,
              delivery.owner.namespace == MediaAccountScope(session: session).cacheNamespace,
              delivery.owner.credentialRevision == LibraryTransferOwner.digest(session.accessToken) else { return false }
        let reuseRoute = routeStatus == .connected && activeRoute != nil
            && activeRoute?.endpoint == delivery.owner.endpoint
            && validatedNetworkPathSignature == lastNetworkPathSignature && !delivery.requiresRouteValidation
        if !reuseRoute {
            // Recovery validates identity/reachability, but a delivered thumbnail
            // must not launch unrelated index discovery as an activation side effect.
            await reevaluateRoute(trigger: .background, startIndex: false)
        }
        guard backgroundSyncID == id, !Task.isCancelled, routeStatus == .connected,
              let endpoint = activeRoute?.endpoint,
              case let .signedIn(currentSession) = state,
              currentSession.accessToken == session.accessToken,
              MediaAccountScope(session: currentSession).cacheNamespace == delivery.owner.namespace,
              libraryIndex.configureTransferContinuation(session: session, endpoint: endpoint) else { return false }
        do {
            try await libraryTransfers?.configure(session: session, endpoint: endpoint,
                                                  cacheAllowed: LibraryCacheResourceConditions.current.waitReason == nil)
        } catch { return false }
        guard backgroundSyncID == id, !Task.isCancelled else { return false }
        if reuseRoute {
            Self.routeLogger.info("Transfer reconciliation reusing validated active route")
        }
        return await libraryIndex.finishTransferReconciliation(resumeIndex: delivery.hasIndexWork)
    }

    /// id必须匹配当前系统owner；撤销后台备份执行与原索引资格，用户意愿和持久恢复资料保留。
    func endBackgroundSync(id: UUID) {
        guard backgroundSyncID == id else { return }
        media.photoBackups.cancelSystemBackground()
        backgroundSyncID = nil
        backgroundSyncKind = nil
        if !isAppInForeground {
            automaticSyncAllowed = false
            routeGeneration += 1
            cancelRouteRecovery()
            preparationGeneration += 1
            preparationTask?.cancel()
            preparationTask = nil
            if isRestoringSession {
                didPrepareSession = false
            }
            libraryIndex.suspend()
        }
        libraryIndex.setBackgroundRefreshOnly(false)
    }

    private func invalidatePreparation() {
        cancelRouteRecovery()
        preparationGeneration += 1
        timelineEndpoint = nil
        isRestoringSession = false
        preparationTask?.cancel()
        preparationTask = nil
        foregroundPreparationTask?.cancel()
        foregroundPreparationTask = nil
        videoOpeningTask?.cancel()
        videoOpeningTask = nil
        media.resumeOpeningPhotosHydration()
        didPrepareSession = true
        foregroundResourcesReady = false
    }

    private func bootstrapLocalLibrary(session: AccountSession, showOpeningWindow: Bool = false) async {
        let generation = preparationGeneration
        guard !ProcessInfo.processInfo.arguments.contains("-ui-testing-signed-in") else { return }
        if showOpeningWindow,
           let opening = await libraryIndex.prepareOpeningTimeline(session: session, limit: TimelineGridOrder.openingWindowLimit()),
           preparationIsCurrent(generation)
        {
            let events = media.openingPhotosEvents()
            photos.bootstrap(opening, openingWindow: true)
            foregroundResourcesReady = true
            // Wait for a displayed tile before asking SQLite for the full catalog.
            // A timeout also lets startup finish if the scene stops displaying Photos.
            await TimelineOpeningWindow.waitForDisplay(events)
            guard preparationIsCurrent(generation) else { return }
            media.resumeOpeningPhotosHydration()
            await finishOpeningPhotosHistory(session: session, generation: generation)
            return
        }
        guard preparationIsCurrent(generation),
              let bootstrap = await libraryIndex.bootstrap(session: session),
              preparationIsCurrent(generation)
        else { return }
        photos.bootstrap(bootstrap.photos)
        videos.bootstrap(bootstrap.videos)
        libraryIndex.completeBootstrapGroupedCatalogs(bootstrap)
    }

    func prepareVideosOpening() async {
        if let videoOpeningTask {
            await videoOpeningTask.value
            return
        }
        guard !Task.isCancelled, isAppInForeground, videos.loadState == .idle,
              case let .signedIn(session) = state else { return }
        let generation = preparationGeneration
        let task = Task(priority: .utility) {
            let opening = await libraryIndex.prepareOpeningTimeline(session: session, limit: TimelineGridOrder.openingWindowLimit(),
                                                                    mediaScope: .videos)
            guard let opening, preparationIsCurrent(generation), isAppInForeground, videos.loadState == .idle else { return }
            videos.bootstrap(opening, openingWindow: true)
        }
        videoOpeningTask = task
        await task.value
        if generation == preparationGeneration {
            videoOpeningTask = nil
        }
    }

    func openVideosTimeline() async {
        let generation = preparationGeneration
        if videos.loadState == .idle, photos.isOpeningWindow, let foregroundPreparationTask {
            await prepareVideosOpening()
            guard preparationIsCurrent(generation) else { return }
            if videos.loadState == .idle {
                media.resumeOpeningPhotosHydration()
                await foregroundPreparationTask.value
            }
        }
        guard preparationIsCurrent(generation) else { return }
        if videos.isOpeningWindow {
            await TimelineOpeningWindow.waitForDisplay(videos.openingDisplayEvents())
            guard preparationIsCurrent(generation) else { return }
            videos.resumeOpeningHistory()
            media.resumeOpeningPhotosHydration()
            return
        }
        await videos.load()
    }

    private func requestOpeningPhotosHistory() async {
        media.resumeOpeningPhotosHydration()
        if let foregroundPreparationTask {
            await foregroundPreparationTask.value
            return
        }
        guard photos.isOpeningWindow || videos.isOpeningWindow, case let .signedIn(session) = state else { return }
        let generation = preparationGeneration
        let task = Task { await finishOpeningPhotosHistory(session: session, generation: generation) }
        foregroundPreparationTask = task
        await task.value
        if generation == preparationGeneration {
            foregroundPreparationTask = nil
        }
    }

    private func finishOpeningPhotosHistory(session: AccountSession, generation: Int) async {
        let bootstrap = await libraryIndex.bootstrap(session: session, completesOpeningWindow: true)
        guard preparationIsCurrent(generation), bootstrap == nil else { return }
        photos.openingHistoryLoadFailed()
        videos.openingHistoryLoadFailed()
    }

    private static func message(for error: Error) -> String {
        if let error = error as? LocalizedError, let message = error.errorDescription {
            return message
        }
        return "Something went wrong. Check the server address and try again."
    }

    private nonisolated static func elapsedMilliseconds(since start: Date) -> Int {
        Int(Date().timeIntervalSince(start) * 1000)
    }
}

private struct EndpointValidationFailureError: Error {
    let failure: EndpointValidationFailure
}

private nonisolated enum RouteEvaluationTrigger: String, Sendable {
    case startup
    case profileSave = "profile-save"
    case networkPath = "network-path"
    case foreground
    case recovery
    case background
}

private nonisolated struct RouteEvaluationOutcome: Sendable {
    let route: ActiveConnectionRoute?
    let validationResults: [RouteValidationResult]
}

private actor RouteValidationAudit {
    private(set) var results: [RouteValidationResult] = []

    func record(_ result: RouteValidationResult) {
        results.append(result)
    }
}

private actor RouteEvaluationGate {
    private var currentTask: Task<Void, Never>?

    /// Cancels any in-flight evaluation and starts a fresh one, so a newer trigger (e.g. the
    /// network path returning) is never left waiting behind a stale, still-running evaluation.
    /// `await`s the newest task's completion, so a caller whose own evaluation got superseded
    /// observes the result of whichever evaluation is currently latest, not a queued rerun of
    /// its own.
    func submit(_ operation: @escaping @Sendable () async -> Void) async {
        currentTask?.cancel()
        let task = Task { await operation() }
        currentTask = task
        await task.value
    }
}

private nonisolated struct NetworkPathSignature: Equatable, Sendable {
    let status: String
    let interfaces: [String]
    let gateways: [String]
    let isExpensive: Bool
    let isConstrained: Bool
    let usesWiFi: Bool
    let usesOther: Bool
    let supportsDNS: Bool
    let supportsIPv4: Bool
    let supportsIPv6: Bool

    init(_ path: NWPath) {
        status = String(describing: path.status)
        interfaces = path.availableInterfaces
            .map { "\($0.type):\($0.name)" }
            .sorted()
        gateways = path.gateways.map(String.init(describing:)).sorted()
        usesWiFi = path.usesInterfaceType(.wifi)
        usesOther = path.usesInterfaceType(.other)
        isExpensive = path.isExpensive
        isConstrained = path.isConstrained
        supportsDNS = path.supportsDNS
        supportsIPv4 = path.supportsIPv4
        supportsIPv6 = path.supportsIPv6
    }

    /// usesWiFi为合成接口，isSatisfied为连通性快照；只替代NWPath值，不替代服务端真实route验证。
    static func test(usesWiFi: Bool, isSatisfied: Bool = true) -> NetworkPathSignature {
        NetworkPathSignature(
            status: isSatisfied ? "satisfied" : "unsatisfied",
            interfaces: [usesWiFi ? "wifi:test" : "cellular:test"],
            gateways: [],
            isExpensive: !usesWiFi,
            isConstrained: false,
            usesWiFi: usesWiFi,
            usesOther: false,
            supportsDNS: true,
            supportsIPv4: true,
            supportsIPv6: true
        )
    }

    private init(
        status: String,
        interfaces: [String],
        gateways: [String],
        isExpensive: Bool,
        isConstrained: Bool,
        usesWiFi: Bool,
        usesOther: Bool,
        supportsDNS: Bool,
        supportsIPv4: Bool,
        supportsIPv6: Bool
    ) {
        self.status = status
        self.interfaces = interfaces
        self.gateways = gateways
        self.isExpensive = isExpensive
        self.isConstrained = isConstrained
        self.usesWiFi = usesWiFi
        self.usesOther = usesOther
        self.supportsDNS = supportsDNS
        self.supportsIPv4 = supportsIPv4
        self.supportsIPv6 = supportsIPv6
    }
}

private extension ConnectionProfileDraft {
    var addresses: [String] {
        let local = primaryAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        return ([local] + fallbackAddresses).filter {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}

extension AccountSession {
    nonisolated static let fixture = AccountSession(
        apiURL: URL(string: "https://immich.example/api")!,
        accessToken: "ui-test-token",
        userID: "ui-test-user",
        userEmail: "ender@example.com",
        name: "Ender",
        isAdmin: true,
        serverVersion: .init(major: 3, minor: 2, patch: 0, prerelease: nil)
    )
}
