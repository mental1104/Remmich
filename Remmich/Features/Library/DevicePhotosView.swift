import Photos
import SwiftUI

/// A separate full Photos catalog, sharing the existing local viewer and its PhotoKit-only read path.
/// Opening this page neither enrolls backup nor turns an unmatched item into a remote absence claim.
struct DevicePhotosView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var state: DevicePhotosPageState
    let tabSelectionState: NativeTabSelectionState?
    let viewerPresentations: AssetViewerPresentationStore?
    @Binding var tabBarTop: CGFloat

    init(scope: MediaAccountScope, media: MediaLibraryController? = nil, tabSelectionState: NativeTabSelectionState? = nil,
         viewerPresentations: AssetViewerPresentationStore? = nil, tabBarTop: Binding<CGFloat> = .constant(0))
    {
        _state = State(initialValue: DevicePhotosPageState(scope: scope, presenceOwner: media))
        self.tabSelectionState = tabSelectionState
        self.viewerPresentations = viewerPresentations
        _tabBarTop = tabBarTop
    }

    var body: some View {
        SavedPhotosView(library: state.library, tabSelectionState: tabSelectionState,
                        viewerPresentations: viewerPresentations, tabBarTop: $tabBarTop,
                        preparedTimelines: state.timelines)
            .task {
                state.library.startObserving()
                await state.library.loadIfNeeded()
                state.writeDiagnostics()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    state.library.startObserving()
                    Task { await state.library.refresh() }
                } else {
                    state.library.stopObserving()
                }
            }
            .onChange(of: state.library.catalogRevision) { state.writeDiagnostics() }
            .onDisappear { state.library.stopObserving() }
            .accessibilityIdentifier("phone-photo-library")
    }
}

@MainActor private final class DevicePhotosPageState {
    let library: SavedPhotosLibrary
    let timelines: [SavedPhotosMedia: SavedPhotosTimelineState]

    init(scope: MediaAccountScope, presenceOwner: MediaLibraryController?) {
        let library = SavedPhotosLibrary(allPhotos: true)
        self.library = library
        library.configure(.init(scope: scope, journal: nil))
        timelines = Dictionary(uniqueKeysWithValues: SavedPhotosMedia.allCases.map {
            ($0, SavedPhotosTimelineState(library: library, scope: scope, kind: $0, presenceOwner: presenceOwner))
        })
    }

    func writeDiagnostics() {
        #if DEBUG
            let data: [String: Any] = ["fullPhotosCatalog": true, "count": library.items.count,
                                       "limited": library.limited, "ready": library.state == .ready,
                                       "newestCapture": library.items.first?.asset.creationDate?.timeIntervalSince1970 ?? 0,
                                       "startsBackup": false, "recordedAt": Date().timeIntervalSince1970]
            if let encoded = try? JSONSerialization.data(withJSONObject: data, options: [.sortedKeys]) {
                try? encoded.write(to: URL.documentsDirectory.appendingPathComponent("remmich-device-photos-diagnostics.json"), options: .atomic)
            }
        #endif
    }
}
