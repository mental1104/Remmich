import Nuke
import NukeUI
import Observation
import SwiftUI
import UIKit

@MainActor
@Observable
private final class AlbumsOverviewState {
    var store: AlbumsStore?
    var windowTopInset: CGFloat?
    var hasMeasuredOpeningLayout = false
}

struct AppShellView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var exportScenePhase

    let session: AccountSession
    let profile: ConnectionProfile
    let activeRoute: ActiveConnectionRoute?
    let routeStatus: ConnectionRouteStatus
    let photos: PhotosTimelineStore
    let videos: PhotosTimelineStore
    let assetDetails: any AssetDetailReading
    let albumSource: any AlbumReading & TimelineReading
    let presentation: PhotosPresentationState
    let media: MediaLibraryController
    let libraryIndex: LibraryIndexController
    let saveProfile: (ConnectionProfileDraft) async -> ConnectionProfileSaveResult
    let signOut: (Bool) async -> Void
    var primaryContentLoadingChanged: ((Bool) -> Void)?
    var sessionController: AppSessionController?

    @State private var tabSelectionState = NativeTabSelectionState()
    @State private var tabContentActivationState = NativeTabContentActivationState()
    @State private var timelineRotationState = TimelineRotationState()
    @State private var photosTimelineRuntime = TimelineSemanticRuntime()
    @State private var videosTimelineRuntime = TimelineSemanticRuntime()
    @State private var tabBarTop: CGFloat = 0
    @State private var compactPhotosTabs = false
    @State private var compactVideosTabs = false
    @State private var groupedMediaOwner: NativeTabDestination = .photos
    @State private var photosScrollRequest = 0
    @State private var videosScrollRequest = 0
    @State private var albumsScrollRequest = 0
    @State private var albumsOverview = AlbumsOverviewState()
    @State private var savedPhotos = SavedPhotosLibrary()
    @State private var libraryOpening = LibraryOpeningState()
    @State private var librarySection: NativeTabDestination = .albums
    @State private var language = AppLanguageSettings.shared
    @State private var videoPresentation = PhotosPresentationState(
        store: UserDefaultsPresentationPreferencesStore(key: "video-presentation-preferences")
    )
    @State private var groupedScrollRequests: [NativeTabDestination: Int] = [:]
    @State private var photosRangeRequest: TimelineLibraryRangeRequest?
    @State private var videosRangeRequest: TimelineLibraryRangeRequest?
    @State private var rangeRequestGeneration = 0
    @State private var photosPath: [PhotosRangeRoute] = []
    @State private var videosPath: [PhotosRangeRoute] = []
    @State private var albumsPath = NavigationPath()
    @State private var albumAfterPathRecovery: AlbumSummary?
    @State private var libraryPath = NavigationPath()
    @State private var libraryNavigationRoot = CardNavigationRoot()
    @State private var libraryPushGeneration = 0
    @State private var libraryCardAfterPathRecovery: LibraryHubDestination?
    @State private var searchPath = NavigationPath()
    @State private var photosSearchPresented = false
    @State private var sidebarSearchRequest: LibrarySidebarSearchRequest?
    @State private var sidebarCollectionRequest: LibrarySidebarCollectionRequest?
    @State private var sidebarOwnsLibraryPath = false
    @State private var sidebarNavigationFailed = false
    @State private var legacyViewerPresented = false
    @State private var viewerPresentations = AssetViewerPresentationStore()
    @State private var photosContentLoading = true
    @State private var videosContentLoading = true

    private var tabShell: some View {
        @Bindable var navigation = tabSelectionState
        // The native tab retains its hosting root across selections.
        let overviewState = albumsOverview
        return NativeAppTabShell(
            selection: $navigation.selection,
            tabBarTop: $tabBarTop,
            rotationState: timelineRotationState,
            contentActivationState: tabContentActivationState,
            preparedDestinations: tabContentActivationState.preparedDestinations,
            compactOwner: compactTabOwner,
            isViewerPresented: viewerPresented,
            pageSwipeEnabled: pageSwipeEnabled,
            albumSearchExpanded: { tabSelectionState.isAlbumSearchExpanded },
            pageInteractionChanged: { tabSelectionState.isPageInteractionActive = $0 },
            photosScrollRequest: photosScrollRequest,
            videosScrollRequest: videosScrollRequest,
            albumsScrollRequest: albumsScrollRequest,
            groupedScrollRequests: groupedScrollRequests,
            groupedMediaOwner: groupedMediaOwner,
            timelineRangeRequestGeneration: rangeRequestGeneration,
            languageCode: language.selection.resolvedCode(),
            librarySection: librarySection,
            libraryAtRoot: librarySection == .albums ? albumsPath.isEmpty : libraryPath.isEmpty,
            selectLibrarySection: { section in
                librarySection = section
                tabSelectionState.selection = section
            },
            libraryContentRevision: .init(
                profile: profile,
                activeRoute: activeRoute,
                routeStatus: routeStatus
            ),
            photosRetapped: {
                photosScrollRequest &+= 1
                compactPhotosTabs = false
            },
            videosRetapped: {
                videosScrollRequest &+= 1
                compactVideosTabs = false
            },
            albumsRetapped: retapAlbums,
            libraryRetapped: retapLibrary,
            groupedTabRetapped: { destination in
                groupedScrollRequests[destination, default: 0] &+= 1
            },
            account: AnyView(
                NavigationStack {
                    MyView(session: session, profile: profile, activeRoute: activeRoute, routeStatus: routeStatus,
                           libraryIndex: libraryIndex, saveProfile: saveProfile, signOut: signOut, sessionController: sessionController)
                }
            ),
            photos: AnyView(
                NativeTabContentGate(
                    destination: .photos,
                    title: "Photos",
                    activationState: tabContentActivationState
                ) {
                    NavigationStack {
                        PhotosView(
                            store: photos,
                            presentation: presentation,
                            media: media,
                            assetDetails: assetDetails,
                            navigationPath: $photosPath,
                            tabBarTop: $tabBarTop,
                            rotationState: timelineRotationState,
                            timelineRuntime: photosTimelineRuntime,
                            scrollToLatestRequest: photosScrollRequest,
                            requestedLibraryRange: photosRangeRequest,
                            requestedLibraryRangeHandled: { photosRangeRequest = nil },
                            compactChromeChanged: { compact in
                                compactPhotosTabs = compact
                                if compact, tabSelectionState.selection == .photos {
                                    groupedMediaOwner = .photos
                                }
                            },
                            viewerVisibilityChanged: setViewerPresented,
                            loadingVisibilityChanged: primaryContentLoadingChanged == nil ? nil : { photosContentLoading = $0 },
                            tabSelectionState: tabSelectionState,
                            tabDestination: .photos,
                            viewerPresentations: viewerPresentations,
                            showAccount: showAccount,
                            sidebarNavigation: navigateSidebar
                        )
                        .safeAreaInset(edge: .bottom, spacing: 0) {
                            if !viewerPresented {
                                photosSearchHandle
                            }
                        }
                        .overlay {
                            if photosSearchPresented {
                                SearchView(source: albumSource as? ImmichTimelineRepository, media: media,
                                           assetDetails: assetDetails, showAccount: showAccount,
                                           sidebarRequest: sidebarSearchRequest, sidebarRequestConsumed: { id in
                                               if sidebarSearchRequest?.id == id {
                                                   sidebarSearchRequest = nil
                                               }
                                           })
                                           .background(.background)
                                           .safeAreaInset(edge: .top, spacing: 0) {
                                               HStack {
                                                   Text("Search").font(.headline)
                                                   Spacer()
                                                   Button("Close") { photosSearchPresented = false }
                                                       .accessibilityIdentifier("photos-search-close")
                                               }.padding().background(.bar)
                                           }
                                           .accessibilityIdentifier("photos-inline-search")
                            }
                        }
                    }
                }
            ),
            videos: AnyView(
                NativeTabContentGate(
                    destination: .videos,
                    title: "Videos",
                    activationState: tabContentActivationState
                ) {
                    NavigationStack {
                        PhotosView(
                            store: videos,
                            presentation: videoPresentation,
                            media: media,
                            assetDetails: assetDetails,
                            navigationPath: $videosPath,
                            tabBarTop: $tabBarTop,
                            rotationState: timelineRotationState,
                            timelineRuntime: videosTimelineRuntime,
                            scrollToLatestRequest: videosScrollRequest,
                            requestedLibraryRange: videosRangeRequest,
                            requestedLibraryRangeHandled: { videosRangeRequest = nil },
                            contentName: "Videos",
                            rootAccessibilityID: "videos-root",
                            compactChromeChanged: { compact in
                                compactVideosTabs = compact
                                if compact, tabSelectionState.selection == .videos {
                                    groupedMediaOwner = .videos
                                }
                            },
                            viewerVisibilityChanged: setViewerPresented,
                            loadingVisibilityChanged: primaryContentLoadingChanged == nil ? nil : { videosContentLoading = $0 },
                            tabSelectionState: tabSelectionState,
                            tabDestination: .videos,
                            viewerPresentations: viewerPresentations,
                            loadTimeline: {
                                if let sessionController {
                                    await sessionController.openVideosTimeline()
                                } else {
                                    await videos.load()
                                }
                            },
                            showAccount: showAccount,
                            sidebarNavigation: navigateSidebar
                        )
                    }
                }
            ),
            albums: AnyView(
                NativeTabContentGate(
                    destination: .albums,
                    title: "Albums",
                    activationState: tabContentActivationState
                ) {
                    if let store = overviewState.store, overviewState.windowTopInset != nil {
                        NavigationStack(path: $albumsPath) {
                            AlbumsView(store: store, source: albumSource, media: media, assetDetails: assetDetails,
                                       activeEndpoint: activeRoute?.endpoint,
                                       scrollToLatestRequest: albumsScrollRequest,
                                       persistence: sessionController?.libraryIndexStore, scope: MediaAccountScope(session: session),
                                       viewerPresentations: viewerPresentations,
                                       tabSelectionState: tabSelectionState, tabBarTop: $tabBarTop,
                                       navigationPath: $albumsPath,
                                       windowTopInset: 0,
                                       showsLoadingOverlay: primaryContentLoadingChanged == nil,
                                       openingLayoutMeasured: { overviewState.hasMeasuredOpeningLayout = true },
                                       openAlbum: openAlbum,
                                       showAccount: showAccount)
                        }
                    }
                }
            ),
            library: AnyView(
                NativeTabContentGate(
                    destination: .library,
                    title: "Library",
                    activationState: tabContentActivationState
                ) {
                    NavigationStack(path: $libraryPath) {
                        LibraryView(
                            collections: PreviewFixtures.collections,
                            exports: media.exports,
                            savedPhotos: savedPhotos,
                            media: media,
                            collectionSource: sessionController?.timeline,
                            assetDetails: assetDetails,
                            session: session,
                            libraryIndex: libraryIndex,
                            navigationPath: $libraryPath,
                            navigationRoot: libraryNavigationRoot,
                            openLibraryCard: openLibraryCard,
                            reconcileNavigationRoot: reconcileLibraryNavigationRoot,
                            sessionController: sessionController,
                            tabSelectionState: tabSelectionState,
                            viewerPresentations: viewerPresentations,
                            tabBarTop: $tabBarTop,
                            viewerVisibilityChanged: setViewerPresented,
                            opening: libraryOpening,
                            hubReadyForRotation: tabContentActivationState.isHydrated(.library)
                        )
                    }
                }
            ),
            years: AnyView(
                NativeTabContentGate(
                    destination: .years,
                    title: "Years",
                    activationState: tabContentActivationState
                ) {
                    PhotosGroupedTabView(
                        kind: .years,
                        isSelected: tabSelectionState.selection == .years,
                        scrollToLatestRequest: groupedScrollRequests[.years, default: 0],
                        tabBarTop: tabBarTop,
                        store: groupedMediaStore,
                        presentation: groupedMediaPresentation,
                        media: media,
                        assetDetails: assetDetails,
                        contentName: groupedMediaContentName,
                        rangePinched: pinchGroupedRange,
                        timelineRuntime: groupedTimelineRuntime,
                        returnToTimeline: returnGroupedTimelineToRoot,
                        viewerVisibilityChanged: setViewerPresented,
                        showAccount: showAccount
                    )
                    .id(groupedMediaOwner)
                }
            ),
            months: AnyView(
                NativeTabContentGate(
                    destination: .months,
                    title: "Months",
                    activationState: tabContentActivationState
                ) {
                    PhotosGroupedTabView(
                        kind: .months,
                        isSelected: tabSelectionState.selection == .months,
                        scrollToLatestRequest: groupedScrollRequests[.months, default: 0],
                        tabBarTop: tabBarTop,
                        store: groupedMediaStore,
                        presentation: groupedMediaPresentation,
                        media: media,
                        assetDetails: assetDetails,
                        contentName: groupedMediaContentName,
                        rangePinched: pinchGroupedRange,
                        timelineRuntime: groupedTimelineRuntime,
                        returnToTimeline: returnGroupedTimelineToRoot,
                        viewerVisibilityChanged: setViewerPresented,
                        showAccount: showAccount
                    )
                    .id(groupedMediaOwner)
                }
            ),
            weeks: AnyView(
                NativeTabContentGate(
                    destination: .weeks,
                    title: "Weeks",
                    activationState: tabContentActivationState
                ) {
                    PhotosGroupedTabView(
                        kind: .weeks,
                        isSelected: tabSelectionState.selection == .weeks,
                        scrollToLatestRequest: groupedScrollRequests[.weeks, default: 0],
                        tabBarTop: tabBarTop,
                        store: groupedMediaStore,
                        presentation: groupedMediaPresentation,
                        media: media,
                        assetDetails: assetDetails,
                        contentName: groupedMediaContentName,
                        rangePinched: pinchGroupedRange,
                        timelineRuntime: groupedTimelineRuntime,
                        returnToTimeline: returnGroupedTimelineToRoot,
                        viewerVisibilityChanged: setViewerPresented,
                        showAccount: showAccount
                    )
                    .id(groupedMediaOwner)
                }
            ),
            search: AnyView(
                NativeTabContentGate(
                    destination: .search,
                    title: "Explore",
                    activationState: tabContentActivationState
                ) {
                    NavigationStack {
                        if let source = albumSource as? ImmichTimelineRepository {
                            LibraryRandomPhotosView(source: source, media: media, assetDetails: assetDetails,
                                                    pageTitle: "Explore")
                        } else {
                            ContentUnavailableView("Explore", systemImage: "safari",
                                                   description: Text("Connect to your library to explore photos."))
                        }
                    }
                }
            ),
            searchNavigationRequestID: sidebarSearchRequest?.id,
            photosSearchPresented: photosSearchPresented,
            searchAccountGeneration: media.management.generation,
            locations: sessionController?.locations
        )
    }

    /// Search owns a small dedicated drag surface; ordinary grid scrolling keeps its recognizer.
    private var photosSearchHandle: some View {
        Button {
            photosSearchPresented = true
        } label: {
            Label("Search", systemImage: "magnifyingglass")
                .font(.subheadline)
                .padding(.horizontal, 20).padding(.vertical, 10)
                .frame(maxWidth: .infinity)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .background(.bar)
        .accessibilityIdentifier("photos-search-handle")
        .accessibilityHint("Opens search and library filters")
        .simultaneousGesture(DragGesture(minimumDistance: 15).onEnded { value in
            if value.translation.height < -30, abs(value.translation.height) > abs(value.translation.width) {
                photosSearchPresented = true
            }
        })
    }

    private var sidebarShell: some View {
        let overviewState = albumsOverview
        return tabShell
            .task(id: sidebarCollectionRequest?.id) { await openSidebarCollection() }
            .onChange(of: media.management.generation) { _, _ in
                sidebarSearchRequest = nil
                photosSearchPresented = false
                sidebarCollectionRequest = nil
                sidebarNavigationFailed = false
                if sidebarOwnsLibraryPath {
                    libraryCardAfterPathRecovery = nil
                    libraryPushGeneration &+= 1
                    clearLibraryNavigationPath()
                    sidebarOwnsLibraryPath = false
                }
            }
            .alert("Unable to open collection", isPresented: $sidebarNavigationFailed) {
                Button("OK", role: .cancel) {}
            } message: { Text("Please open the sidebar and try again.") }
            .nativeEdgeBackRoot()
            .ignoresSafeArea(.container, edges: .all)
            .background {
                TimelineWindowSafeAreaReader { inset in
                    guard overviewState.windowTopInset != inset else { return }
                    overviewState.windowTopInset = inset
                }
            }
            .environment(\.accountAvatarMedia, media)
            // 同一管理观察器交付日期/伙伴索引核对，并通知原备份Controller；两条消费路径共用原账号上下文。
            .onChange(of: media.management.revision) { _, _ in
                sessionController?.libraryIndex.syncNow(metadataDates: media.management.takeMetadataDateProjections(),
                                                        partnerTimelineRefresh: media.management.takePartnerTimelineRefreshRequest(), manager: media.management)
                media.photoBackups.automaticLibraryChanged()
                media.photoBackupAlbumAutomation.managementChanged(media.management.revision)
            }
            .onChange(of: media.photoBackups.running) {
                _, running in if !running {
                    media.photoBackupAlbumAutomation.contentsChanged()
                }
            }
            .onChange(of: media.localMediaMatches.revision) { _, _ in media.photoBackupAlbumAutomation.contentsChanged() }
            .onChange(of: media.localMediaMatches.running) {
                _, running in if !running {
                    media.photoBackupAlbumAutomation.contentsChanged()
                }
            }
            .onChange(of: media.photoBackupAlbumSync.state.mappings) { _, _ in media.photoBackupAlbumAutomation.contentsChanged() }
            .onAppear { media.logShellPresented() }
    }

    private var lifecycleShell: some View {
        sidebarShell
            .task(id: "\(exportScenePhase):\(routeStatus):\(activeRoute?.endpoint.absoluteString ?? ""):\(session.userID)") {
                guard exportScenePhase == .active, routeStatus == .connected else { return }
                while !Task.isCancelled {
                    await libraryIndex.discoverServerUpdates(visibleSummaries: photos.bucketSummaries)
                    do { try await Task.sleep(for: .seconds(15)) } catch { return }
                }
            }
            .task(id: media.hasShownStartupPhoto || photos.loadState == .empty) {
                #if DEBUG
                    guard media.hasShownStartupPhoto || photos.loadState == .empty,
                          let probe = LiveDeviceAcceptanceProbe.current, probe.claimShellNavigation() else { return }
                    tabSelectionState.selection = probe.scenario == .cache ? .account : probe.scenario == .video ? .videos : .photos
                    if probe.scenario == .arrivals, let sessionController {
                        probe.startArrivals(session: sessionController)
                    }
                #endif
            }
            .onChange(of: media.photoBackups.backgroundAutomaticEnabled) { _, _ in
                // 冷恢复或明确修改同意后更新原系统请求；不会移动已排请求的最早日期。
                LibraryBackgroundSyncCoordinator.shared.scheduleNextSync()
            }
            .onChange(of: media.scope, initial: true) { _, _ in media.exports.detailReader = assetDetails }
            .onChange(of: exportScenePhase, initial: true) { _, phase in
                media.exports.sceneActivityChanged(active: phase == .active)
                media.photoBackups.automaticConditionsChanged(using: media.management, scope: media.scope, active: phase == .active)
                media.photoBackupAlbumAutomation.conditionsChanged(using: media.management, scope: media.scope, active: phase == .active)
                if phase == .active {
                    // 恢复当前账号本机关联；只检查已有权限，重复前台事件复用当前扫描，不主动弹授权框。
                    media.localMediaMatches.restoreAndRefresh(using: media.management, scope: media.scope)
                    Task { await media.exports.reconcile() }
                }
            }
            .onChange(of: isPrimaryContentLoading, initial: true) { _, loading in
                primaryContentLoadingChanged?(loading)
            }
            .overlay(alignment: .topLeading) {
                #if DEBUG
                    if ProcessInfo.processInfo.arguments.contains("-ui-testing-range-library") {
                        Text(String(describing: tabBarTop))
                            .frame(width: 1, height: 1)
                            .opacity(0.01)
                            .allowsHitTesting(false)
                            .accessibilityIdentifier("timeline-test-tab-bar-top")
                    }
                #endif
            }
            .accessibilityHidden(viewerPresentations.activeID != nil)
            .overlay { AssetViewerPresentationOverlay(presentations: viewerPresentations) }
            .onChange(of: viewerPresented || !viewerPresentations.entries.isEmpty) { _, presented in
                libraryIndex.setTimelinePublicationDeferred(presented)
            }
    }

    private var preparedShell: some View {
        let overviewState = albumsOverview
        return lifecycleShell
            .task(id: media.hasShownStartupPhoto || photos.loadState == .empty) {
                guard let sessionController, media.hasShownStartupPhoto || photos.loadState == .empty else { return }
                if !tabContentActivationState.isHydrated(.search) {
                    tabContentActivationState.prepare(.search)
                }
                async let videoOpening: Void = prepareVideosOpening(using: sessionController)
                if !tabContentActivationState.isHydrated(.library) {
                    tabContentActivationState.prepare(.library)
                }
                await prepareAlbumsOpening(in: overviewState, preloading: true)
                await videoOpening
            }
            .task(id: libraryCoverRequest) {
                guard libraryCoverRequest.isActive, let source = sessionController?.timeline, let window = openingWindow else { return }
                await libraryOpening.prepareCovers(source: source, media: media, viewport: .init(window: window), camera: libraryCameraMetadata)
                if !Task.isCancelled, libraryCoverRequest.endpoint != nil {
                    libraryIndex.collections.start()
                }
            }
            .task(id: libraryPath.isEmpty && mayWarmLibraryCovers ? libraryIndex.collections.publicationRevision : nil) {
                guard libraryPath.isEmpty, libraryIndex.collections.publicationRevision > 0, mayWarmLibraryCovers,
                      let source = sessionController?.timeline, let window = openingWindow else { return }
                await libraryOpening.refreshIndexedCovers(revision: libraryIndex.collections.publicationRevision,
                                                          source: source, media: media, viewport: .init(window: window),
                                                          camera: libraryCameraMetadata)
            }
            .task(id: libraryIndex.collections.featureRevision) {
                guard libraryIndex.collections.featureRevision > 0, let source = sessionController?.timeline else { return }
                await libraryOpening.refreshIndexedPreferences(source: source)
            }
            .task(id: libraryCoverEndpoint == nil ? nil : libraryIndex.thumbnailWarmingLastUpdatedAt) {
                guard libraryCoverEndpoint != nil, libraryIndex.thumbnailWarmingLastUpdatedAt != nil,
                      let scale = openingWindow?.traitCollection.displayScale else { return }
                await libraryOpening.refreshIncompleteTakenCover(media: media, scale: scale)
            }
            .task(id: libraryPlacesCoverRequest) {
                guard let request = libraryPlacesCoverRequest, let sessionController, let scale = openingWindow?.traitCollection.displayScale else {
                    libraryOpening.placesCover.stop()
                    return
                }
                await libraryOpening.placesCover.prepare(store: sessionController.libraryIndexStore, scope: MediaAccountScope(session: session),
                                                         locations: sessionController.locations, dark: request.dark, scale: scale)
            }
            .task(id: libraryDestinationRequest) {
                guard libraryDestinationRequest.isActive else {
                    libraryOpening.stopDestinationImages()
                    return
                }
                guard let window = openingWindow else { return }
                let viewport = LibraryOpeningViewport(window: window)
                if let source = sessionController?.timeline {
                    await libraryOpening.prepareDestinations(source: source, media: media, viewport: viewport, camera: libraryCameraMetadata)
                }
            }
            .onChange(of: libraryIndex.lastUpdatedAt) {
                guard libraryCoverEndpoint != nil else { return }
                libraryIndex.collections.start()
            }
            .onChange(of: mayWarmLibraryCovers, initial: true) { _, active in
                if active {
                    savedPhotos.startObserving()
                } else {
                    savedPhotos.stopObserving()
                }
            }
            .onDisappear { savedPhotos.stopObserving() }
    }

    private var inventoryShell: some View {
        let inventoryContext = downloadsInventoryContext
        let historyCoverID = inventoryContext == nil ? nil : media.exports.latestCompletedDownload?.id
        return preparedShell
            .task(id: inventoryContext) {
                guard let context = inventoryContext else { return }
                await prepareSavedPhotosInventory(context)
                if !Task.isCancelled, let item = savedPhotos.items.first, let scale = openingWindow?.traitCollection.displayScale {
                    await savedPhotos.prepareCardCover(.init(item: item, pixels: LibraryCollectionCardMetrics.coverPixels(scale: scale)))
                }
            }
            .task(id: tabSelectionState.selection == .library ? inventoryContext : nil) {
                guard tabSelectionState.selection == .library, let context = inventoryContext, let window = openingWindow else { return }
                let viewport = LibraryOpeningViewport(window: window)
                libraryOpening.prepareHistoryRows(media: media, viewport: viewport)
                await prepareSavedPhotosInventory(context)
                guard !Task.isCancelled else { return }
                await libraryOpening.prepareDownloads(library: savedPhotos, scope: context.scope, viewport: viewport)
            }
            .task(id: historyCoverID) {
                guard let id = historyCoverID, let job = media.exports.latestCompletedDownload, job.id == id,
                      let context = inventoryContext, let scale = openingWindow?.traitCollection.displayScale else { return }
                await prepareSavedPhotosInventory(context)
                guard !Task.isCancelled else { return }
                await libraryOpening.prepareHistoryCover(job, savedPhotos: savedPhotos, media: media, scale: scale)
            }
    }

    var body: some View {
        let overviewState = albumsOverview
        return inventoryShell
            .task(id: tabSelectionState.selection) {
                guard tabSelectionState.selection == .albums else { return }
                await prepareAlbumsOpening(in: overviewState, preloading: false)
            }
            .task(id: albumsPath.count) { await recoverAlbumNavigation() }
            .task(id: libraryPath.count) { await recoverLibraryNavigation() }
            .onChange(of: tabSelectionState.selection) { previous, current in
                if current != .library {
                    sidebarCollectionRequest = nil
                }
                if current != .photos {
                    sidebarSearchRequest = nil
                    photosSearchPresented = false
                }
                if current == .albums || current == .library {
                    librarySection = current
                }
                if previous == .albums, current != .albums {
                    albumAfterPathRecovery = nil
                    media.cancelPrefetching()
                }
                if previous == .library, current != .library {
                    libraryCardAfterPathRecovery = nil
                }
                if current == .library {
                    reconcileLibraryNavigationRoot()
                }
                if current != .photos, current != .videos {
                    media.resumeOpeningPhotosHydration()
                }
                guard current == .years || current == .months || current == .weeks else { return }
                if previous == .photos {
                    photosTimelineRuntime.beginGrouping()
                } else if previous == .videos {
                    videosTimelineRuntime.beginGrouping()
                }
            }
            .onDisappear {
                tabSelectionState.isPageInteractionActive = false
                viewerPresentations.removeAll()
            }
            .environment(\.assetLocations, sessionController?.locations)
    }

    private func retapAlbums() {
        albumAfterPathRecovery = nil
        if albumsPath.isEmpty {
            albumsScrollRequest &+= 1
        } else {
            withAnimation { albumsPath.removeLast() }
        }
    }

    private func retapLibrary() {
        libraryCardAfterPathRecovery = nil
        if !libraryPath.isEmpty, !libraryOpening.places.dismissSelectedPlace() {
            withAnimation { libraryPath.removeLast() }
        }
    }

    private func openAlbum(_ album: AlbumSummary, listIsSettledRoot: Bool) {
        guard tabSelectionState.canActivateContent(in: .albums), albumAfterPathRecovery == nil else { return }
        if albumsPath.isEmpty {
            pushAlbum(album)
        } else if listIsSettledRoot {
            // An interrupted native zoom can leave the bound path ahead of the visible stack.
            albumAfterPathRecovery = album
            var transaction = Transaction(animation: nil)
            transaction.disablesAnimations = true
            withTransaction(transaction) { albumsPath = NavigationPath() }
        }
    }

    private func pushAlbum(_ album: AlbumSummary) {
        withAnimation { albumsPath.append(album) }
    }

    private func recoverAlbumNavigation() async {
        // The tab host retains its content. Observe the cleared path from the shell.
        guard albumsPath.isEmpty, let album = albumAfterPathRecovery else { return }
        await Task.yield()
        guard !Task.isCancelled, albumsPath.isEmpty, albumAfterPathRecovery == album else { return }
        albumAfterPathRecovery = nil
        guard tabSelectionState.canActivateContent(in: .albums) else { return }
        pushAlbum(album)
    }

    private func recoverLibraryNavigation() async {
        guard libraryPath.isEmpty else { return }
        libraryOpening.places.dismissSelectedPlace()
        guard let card = libraryCardAfterPathRecovery else { return }
        await Task.yield()
        guard !Task.isCancelled, libraryPath.isEmpty, libraryCardAfterPathRecovery == card else { return }
        libraryCardAfterPathRecovery = nil
        guard tabSelectionState.canActivateContent(in: .library) else { return }
        pushLibraryCard(card)
    }

    /// Navigation only: Photos/Videos retain their original runtime and scroll position.
    private func navigateSidebar(_ action: LibrarySidebarAction, owner: UUID) {
        guard owner == media.management.generation else { return }
        sidebarNavigationFailed = false
        switch action {
        case .photos: tabSelectionState.selection = .photos
        case .videos: tabSelectionState.selection = .videos
        case .albums:
            librarySection = .albums
            tabSelectionState.selection = .albums
        case let .savedSearch(query):
            photosSearchPresented = true
            sidebarSearchRequest = LibrarySidebarSearchRequest(owner: owner, query: query, showsPresets: false)
            tabSelectionState.selection = .photos
        case .savedSearches:
            photosSearchPresented = true
            sidebarSearchRequest = LibrarySidebarSearchRequest(owner: owner, query: nil, showsPresets: true)
            tabSelectionState.selection = .photos
        case .favorites, .archive, .trash:
            sidebarCollectionRequest = LibrarySidebarCollectionRequest(owner: owner, action: action)
            librarySection = .library
            tabSelectionState.selection = .library
        }
    }

    private func openSidebarCollection() async {
        guard let request = sidebarCollectionRequest,
              request.owner == media.management.generation,
              let collection = request.action.collection else { return }
        libraryCardAfterPathRecovery = nil
        libraryPushGeneration &+= 1
        if !libraryPath.isEmpty {
            clearLibraryNavigationPath()
        }
        // Wait only for the native tab/navigation transition, never a full-library read.
        for _ in 0 ..< 100 {
            guard !Task.isCancelled, sidebarCollectionRequest?.id == request.id,
                  request.owner == media.management.generation else { return }
            if tabSelectionState.canActivateContent(in: .library), libraryNavigationRoot.isSettledRoot {
                let source: any TimelineReading = if let sessionController {
                    sessionController.timeline
                } else {
                    albumSource
                }
                let card = LibraryHubDestination(id: request.id) {
                    AnyView(SidebarLibraryCollection(owner: request.owner, collection: collection, source: source,
                                                     media: media, assetDetails: assetDetails,
                                                     navigation: tabSelectionState, viewerPresentations: viewerPresentations,
                                                     tabBarTop: $tabBarTop))
                }
                sidebarOwnsLibraryPath = true
                pushLibraryCard(card)
                if sidebarCollectionRequest?.id == request.id {
                    sidebarCollectionRequest = nil
                }
                return
            }
            do { try await Task.sleep(for: .milliseconds(20)) } catch { return }
        }
        guard !Task.isCancelled, sidebarCollectionRequest?.id == request.id,
              request.owner == media.management.generation else { return }
        sidebarCollectionRequest = nil
        sidebarNavigationFailed = true
    }

    private func openLibraryCard(_ card: LibraryHubDestination) {
        guard tabSelectionState.canActivateContent(in: .library), libraryCardAfterPathRecovery == nil else { return }
        if libraryPath.isEmpty {
            pushLibraryCard(card)
        } else if libraryNavigationRoot.isSettledRoot {
            libraryCardAfterPathRecovery = card
            clearLibraryNavigationPath()
        }
    }

    private func pushLibraryCard(_ card: LibraryHubDestination) {
        libraryOpening.places.dismissSelectedPlace()
        libraryPushGeneration &+= 1
        withAnimation { libraryPath.append(card) }
    }

    private func reconcileLibraryNavigationRoot() {
        guard !libraryPath.isEmpty, libraryCardAfterPathRecovery == nil else { return }
        let generation = libraryPushGeneration
        Task { @MainActor in
            if let transition = libraryNavigationRoot.transitionCoordinator,
               transition.animate(alongsideTransition: nil, completion: { _ in
                   Task { @MainActor in clearStaleLibraryPath(generation: generation) }
               })
            {
                return
            }
            clearStaleLibraryPath(generation: generation)
        }
    }

    private func clearStaleLibraryPath(generation: Int) {
        guard libraryPushGeneration == generation, tabSelectionState.selection == .library,
              !libraryPath.isEmpty, libraryCardAfterPathRecovery == nil, libraryNavigationRoot.isSettledRoot
        else { return }
        clearLibraryNavigationPath()
    }

    private func clearLibraryNavigationPath() {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { libraryPath = NavigationPath() }
    }

    private func prepareVideosOpening(using sessionController: AppSessionController) async {
        await sessionController.prepareVideosOpening()
        guard !Task.isCancelled, !tabContentActivationState.isHydrated(.videos) else { return }
        let limit = TimelineGridOrder.openingWindowLimit()
        let assets = videos.newestSemanticAssets(limit: limit)
        guard !assets.isEmpty else { return }
        let revision = videos.semanticContentRevision
        let window = openingWindow
        let viewport = window?.bounds.size ?? .zero
        let traits = window?.traitCollection
        let displayScale = traits?.displayScale ?? 1
        let isPhone = traits?.userInterfaceIdiom == .phone
        let dark = traits?.userInterfaceStyle == .dark
        let scale: TimelineSemanticScale = videoPresentation.preferences.assetLayout == .square ? .square : .natural
        let build = Task.detached(priority: .utility) {
            let catalog = TimelineSemanticCatalog(assets: assets)
            guard !Task.isCancelled else { return (catalog, [MediaRequestDescriptor]()) }
            let layout = TimelineSemanticProjection.complete(catalog: catalog, scale: scale, size: viewport, isPhone: isPhone, dark: dark)
            let requests = layout.items.reversed().filter { !$0.isHeader }.map { item in
                TimelineAssetThumbnail.thumbnailDescriptor(for: catalog.assets[item.nodeIndex],
                                                           points: max(item.frame.width, item.frame.height), scale: displayScale)
            }
            return (catalog, requests)
        }
        let (catalog, requests) = await withTaskCancellationHandler { await build.value } onCancel: { build.cancel() }
        guard !Task.isCancelled, media.scope == MediaAccountScope(session: session),
              !tabContentActivationState.isHydrated(.videos),
              revision == videos.semanticContentRevision || assets == videos.newestSemanticAssets(limit: limit) else { return }
        videosTimelineRuntime.preparedOpeningCatalog = catalog
        tabContentActivationState.prepare(.videos)
        await media.prefetchManagedThumbnails(requests)
    }

    private func prepareAlbumsOpening(in overviewState: AlbumsOverviewState, preloading: Bool) async {
        let overview = overviewState.store ?? AlbumsStore(reader: albumSource, persistence: sessionController?.libraryIndexStore,
                                                          scope: MediaAccountScope(session: session))
        if overviewState.store == nil {
            overviewState.store = overview
        }
        await overview.prepareOpening()
        if preloading, overview.hasLoaded, !Task.isCancelled, !tabContentActivationState.isHydrated(.albums) {
            tabContentActivationState.prepare(.albums)
        }
        guard !Task.isCancelled, preloading || tabSelectionState.selection == .albums,
              let window = openingWindow else { return }
        await overview.warmOpeningCovers(media: media, viewport: window.bounds.size, scale: window.traitCollection.displayScale)
    }

    private var openingWindow: UIWindow? {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first
    }

    private struct LibraryDestinationRequest: Equatable {
        let isActive: Bool
        let endpoint: URL?
    }

    private struct LibraryPlacesCoverRequest: Equatable {
        let indexUpdatedAt: Date?
        let metadataUpdatedAt: Date?
        let endpoint: URL?
        let styles: AssetMapStyles?
        let dark: Bool
    }

    private var libraryPlacesCoverRequest: LibraryPlacesCoverRequest? {
        guard let sessionController, mayWarmLibraryCovers else { return nil }
        return .init(indexUpdatedAt: libraryIndex.lastUpdatedAt, metadataUpdatedAt: libraryIndex.thumbnailWarmingLastUpdatedAt,
                     endpoint: libraryReaderEndpoint, styles: sessionController.locations.mapStyles, dark: colorScheme == .dark)
    }

    private var libraryDestinationRequest: LibraryDestinationRequest {
        let active = exportScenePhase == .active && tabSelectionState.selection == .library
        return .init(isActive: active, endpoint: active ? libraryReaderEndpoint : nil)
    }

    private var libraryCoverRequest: LibraryDestinationRequest {
        let active = mayWarmLibraryCovers && (libraryReaderEndpoint != nil || sessionController?.foregroundResourcesReady == true)
        return .init(isActive: active, endpoint: active ? libraryReaderEndpoint : nil)
    }

    private var mayWarmLibraryCovers: Bool {
        exportScenePhase == .active && (media.hasShownStartupPhoto || photos.loadState == .empty || tabSelectionState.selection == .library)
    }

    private var libraryCameraMetadata: LibraryCameraMetadata? {
        sessionController.map { .init(store: $0.libraryIndexStore, scope: MediaAccountScope(session: session), details: $0.persistentAssetDetails) }
    }

    private var libraryCoverEndpoint: URL? {
        mayWarmLibraryCovers ? libraryReaderEndpoint : nil
    }

    private var libraryReaderEndpoint: URL? {
        // Route selection can be visible while the repository is still being configured.
        guard let selected = activeRoute?.endpoint, sessionController?.timelineEndpoint == selected else { return nil }
        return selected
    }

    private var downloadsInventoryContext: SavedPhotosContext? {
        guard mayWarmLibraryCovers, media.exports.ready || media.exports.message != nil else { return nil }
        return SavedPhotosContext(scope: MediaAccountScope(session: session), journal: media.exports.journal)
    }

    private func prepareSavedPhotosInventory(_ context: SavedPhotosContext) async {
        guard !Task.isCancelled else { return }
        savedPhotos.configure(context)
        await savedPhotos.loadIfNeeded(priority: .utility)
    }

    private func showAccount() {
        tabSelectionState.selection = .account
    }

    private func setViewerPresented(_ presented: Bool) {
        legacyViewerPresented = presented
    }

    private var viewerPresented: Bool {
        legacyViewerPresented || viewerPresentations.activeID != nil
    }

    private func pinchGroupedRange(_ kind: PhotosGroupedTabKind, _ gesture: PhotosPinchGesture) {
        switch (kind, gesture.direction) {
        case (.years, .finer):
            tabSelectionState.selection = .months
        case (.months, .coarser):
            tabSelectionState.selection = .years
        case (.months, .finer):
            tabSelectionState.selection = .weeks
        case (.weeks, .coarser):
            tabSelectionState.selection = .months
        case (.weeks, .finer):
            rangeRequestGeneration &+= 1
            let request = TimelineLibraryRangeRequest(
                range: .day,
                generation: rangeRequestGeneration
            )
            if groupedMediaOwner == .videos {
                videosRangeRequest = request
                tabSelectionState.selection = .videos
            } else {
                photosRangeRequest = request
                tabSelectionState.selection = .photos
            }
        case (.years, .coarser):
            break
        }
    }

    private var groupedTimelineRuntime: TimelineSemanticRuntime {
        groupedMediaOwner == .videos ? videosTimelineRuntime : photosTimelineRuntime
    }

    private func returnGroupedTimelineToRoot() {
        groupedTimelineRuntime.prepareRootReturn()
        rangeRequestGeneration &+= 1
        let request = TimelineLibraryRangeRequest(range: .all, generation: rangeRequestGeneration)
        if groupedMediaOwner == .videos {
            videosRangeRequest = request
            tabSelectionState.selection = .videos
        } else {
            photosRangeRequest = request
            tabSelectionState.selection = .photos
        }
    }

    private var compactTabOwner: NativeTabDestination? {
        switch tabSelectionState.selection {
        case .photos: compactPhotosTabs ? .photos : nil
        case .videos: compactVideosTabs ? .videos : nil
        case .weeks, .months, .years: groupedMediaOwner
        default: nil
        }
    }

    private var pageSwipeEnabled: Bool {
        let hasNavigationDestination: Bool = switch tabSelectionState.selection {
        case .photos: !photosPath.isEmpty
        case .videos: !videosPath.isEmpty
        case .albums: !albumsPath.isEmpty
        case .library: !libraryPath.isEmpty
        case .search: !searchPath.isEmpty
        case .account: true
        case .weeks, .months, .years: false
        }
        return RootPageSwipePolicy.allowsPaging(
            viewerPresented: viewerPresented,
            hasNavigationDestination: hasNavigationDestination,
            librarySelected: tabSelectionState.selection == .library,
            libraryAccountPresented: false
        )
    }

    private var isPrimaryContentLoading: Bool {
        guard !viewerPresented else { return false }
        switch tabSelectionState.selection {
        case .photos: return photosPath.isEmpty && photosContentLoading
        case .videos: return videosPath.isEmpty && videosContentLoading
        case .albums:
            return albumsPath.isEmpty && (!tabContentActivationState.isHydrated(.albums)
                || !albumsOverview.hasMeasuredOpeningLayout
                || (albumsOverview.store?.isWaitingForInitialContent ?? true))
        default: return false
        }
    }

    private var groupedMediaStore: PhotosTimelineStore {
        groupedMediaOwner == .videos ? videos : photos
    }

    private var groupedMediaPresentation: PhotosPresentationState {
        groupedMediaOwner == .videos ? videoPresentation : presentation
    }

    private var groupedMediaContentName: String {
        groupedMediaOwner == .videos ? "Videos" : "Photos"
    }
}

private struct NativeTabContentGate<Content: View>: View {
    let destination: NativeTabDestination
    let title: String
    let activationState: NativeTabContentActivationState
    @ViewBuilder let content: () -> Content

    var body: some View {
        if activationState.isHydrated(destination) {
            content()
        } else {
            Color(uiColor: .systemBackground)
                .ignoresSafeArea()
                .accessibilityLabel("Loading \(title)")
        }
    }
}

struct AccountAvatarView: View {
    @Environment(\.accountAvatarMedia) private var media
    @Environment(\.displayScale) private var displayScale

    let size: CGFloat

    var body: some View {
        Group {
            if let media {
                LazyImage(request: media.profileImageRequest(targetPixels: Int(size * displayScale))) { state in
                    if let image = state.image {
                        image.resizable().scaledToFill()
                    } else {
                        Image(systemName: "person.crop.circle")
                            .resizable()
                            .scaledToFit()
                    }
                }
                .pipeline(media.pipeline ?? .shared)
                .onDisappear(.cancel)
            } else {
                Image(systemName: "person.crop.circle")
                    .resizable()
                    .scaledToFit()
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

struct AccountToolbarButton: ToolbarContent {
    let action: () -> Void
    var showsOnPhone = false

    @ToolbarContentBuilder
    var body: some ToolbarContent {
        if showsOnPhone || UIDevice.current.userInterfaceIdiom == .pad {
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: action) {
                    AccountAvatarView(size: 32)
                        .background(Circle().fill(.regularMaterial))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Account")
                .accessibilityIdentifier("account-button")
            }
        }
    }
}

extension EnvironmentValues {
    @Entry var accountAvatarMedia: MediaLibraryController? = nil
}

#Preview {
    let store = PhotosTimelineStore(reader: PreviewTimelineReader())
    AppShellView(
        session: .fixture,
        profile: .init(),
        activeRoute: nil,
        routeStatus: .waitingForNetwork,
        photos: store,
        videos: PhotosTimelineStore(reader: VideoTimelineReader(source: PreviewTimelineReader())),
        assetDetails: PreviewTimelineReader(),
        albumSource: PreviewAlbumReader(),
        presentation: .init(),
        media: .init(),
        libraryIndex: LibraryIndexController(source: PreviewTimelineReader()),
        saveProfile: { _ in .saved(profile: .init()) },
        signOut: { _ in }
    )
}
