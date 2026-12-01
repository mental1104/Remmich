import SwiftUI
import UIKit

struct RootView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var controller = LibraryBackgroundSyncCoordinator.shared.controller
    @State private var presentation = PhotosPresentationState()
    @State private var primaryContentLoading = true

    var body: some View {
        ZStack {
            switch controller.state {
            case .loading:
                Color(uiColor: .systemBackground)
            case .signedOut, .checking, .credentials, .signingIn, .failed:
                OnboardingView(controller: controller)
            case .signingOut:
                Color.clear
            case .signedIn where !controller.foregroundResourcesReady:
                RestoringAppShellView()
            case let .signedIn(session):
                AppShellView(
                    session: session,
                    profile: controller.connectionProfile,
                    activeRoute: controller.activeRoute,
                    routeStatus: controller.routeStatus,
                    photos: controller.photos,
                    videos: controller.videos,
                    assetDetails: controller.assetDetails,
                    albumSource: controller.albums,
                    presentation: presentation,
                    media: controller.media,
                    libraryIndex: controller.libraryIndex,
                    saveProfile: controller.saveConnectionProfile,
                    signOut: controller.signOut,
                    primaryContentLoadingChanged: { primaryContentLoading = $0 },
                    sessionController: controller
                )
                .id(MediaAccountScope(session: session))
            }
        }
        .overlay {
            LoadingStateView(isLoading: loadingLabel != nil, label: loadingLabel ?? "Loading library")
        }
        .task {
            #if DEBUG
                _ = LiveDeviceAcceptanceProbe.current
            #endif
            guard scenePhase != .background else { return }
            await controller.start()
            LibraryBackgroundSyncCoordinator.shared.scheduleNextSync()
        }
        .onChange(of: loadingLabel) { _, label in
            #if DEBUG
                if label == nil, isSignedIn {
                    StartupReadinessTrace.record("loadingOverlayReleased")
                }
            #endif
        }
        .onChange(of: isSignedIn) { _, signedIn in
            if !signedIn {
                primaryContentLoading = true
                if case .signedOut = controller.state {
                    LibraryBackgroundSyncCoordinator.shared.cancel()
                }
            } else {
                LibraryBackgroundSyncCoordinator.shared.scheduleNextSync()
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                LibraryBackgroundSyncCoordinator.shared.enteredForeground()
                AppIconController.shared.refresh()
                Task {
                    await controller.handleForegroundTransition()
                    controller.libraryIndex.resourceConditionsChanged(isAppActive: scenePhase == .active)
                    LibraryBackgroundSyncCoordinator.shared.scheduleNextSync()
                }
            } else if phase == .background {
                LibraryBackgroundSyncCoordinator.shared.enteredBackground()
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.didReceiveMemoryWarningNotification
        )) { _ in
            controller.handleMemoryPressure()
        }
        .onReceive(NotificationCenter.default.publisher(for: ProcessInfo.thermalStateDidChangeNotification)) { _ in
            controller.libraryIndex.resourceConditionsChanged(isAppActive: scenePhase == .active)
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            controller.libraryIndex.resourceConditionsChanged(isAppActive: scenePhase == .active)
        }
    }

    private var loadingLabel: String? {
        switch controller.state {
        case .loading: "Loading library"
        case .signingOut: "Signing out"
        case .signedIn: primaryContentLoading ? "Loading library" : nil
        default: nil
        }
    }

    private var isSignedIn: Bool {
        if case .signedIn = controller.state {
            return true
        }
        return false
    }
}

private struct RestoringAppShellView: View {
    @State private var selectionState = NativeTabSelectionState()
    @State private var activationState = NativeTabContentActivationState()
    @State private var rotationState = TimelineRotationState()
    @State private var tabBarTop: CGFloat = 0

    var body: some View {
        @Bindable var navigation = selectionState
        NativeAppTabShell(
            selection: $navigation.selection,
            tabBarTop: $tabBarTop,
            rotationState: rotationState,
            contentActivationState: activationState,
            compactOwner: nil,
            isViewerPresented: false,
            pageSwipeEnabled: false,
            photosScrollRequest: 0,
            videosScrollRequest: 0,
            groupedScrollRequests: [:],
            groupedMediaOwner: .photos,
            libraryContentRevision: .restoring,
            photosRetapped: {},
            videosRetapped: {},
            libraryRetapped: {},
            groupedTabRetapped: { _ in },
            photos: loadingTab(title: "Photos"),
            videos: loadingTab(title: "Videos"),
            albums: loadingTab(title: "Albums"),
            library: loadingTab(title: "Library"),
            years: loadingTab(title: "Years"),
            months: loadingTab(title: "Months"),
            weeks: loadingTab(title: "Weeks"),
            search: loadingTab(title: "Search")
        )
        .ignoresSafeArea(.container, edges: .all)
        .allowsHitTesting(false)
        .accessibilityIdentifier("restoring-shell")
    }

    private func loadingTab(title: String) -> AnyView {
        AnyView(
            NavigationStack {
                Color.clear
                    .navigationTitle(title)
                    .navigationBarTitleDisplayMode(.inline)
            }
        )
    }
}

#Preview {
    RootView()
}
