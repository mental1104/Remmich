import Foundation
import SwiftUI
import UIKit

/// Sidebar choices select existing destinations; none starts a sync or media write.
nonisolated enum LibrarySidebarAction: Sendable {
    case photos, videos, albums, favorites, archive, trash, savedSearches
    case savedSearch(NativeSearchQuery)

    var collection: LibraryAssetCollection? {
        switch self {
        case .favorites: .favorites
        case .archive: .archive
        case .trash: .trash
        default: nil
        }
    }
}

/// One explicit navigation intent. UUID acknowledgement cannot consume a newer tap,
/// and the account/endpoint generation prevents an old preset crossing accounts.
nonisolated struct LibrarySidebarSearchRequest: Identifiable, Sendable {
    let id = UUID()
    let owner: UUID
    let query: NativeSearchQuery?
    let showsPresets: Bool
}

nonisolated struct LibrarySidebarCollectionRequest: Identifiable, Sendable {
    let id = UUID()
    let owner: UUID
    let action: LibrarySidebarAction
}

/// Read-only sidebar over the existing account preset store. Full conditions are
/// decoded by the same codec as SearchPresetsPanel, including advanced filters.
struct LibraryNavigationSidebar: View {
    let manager: LibraryManagementController
    let destination: NativeTabDestination
    let navigate: (LibrarySidebarAction, UUID) -> Void
    let close: () -> Void
    var sceneControl: AnyView?
    @State private var presets = NativeSearchPresetStore()
    @State private var loadedOwner: UUID?
    @State private var conversionError: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Library").font(.headline)
                Spacer()
                Button("Close", systemImage: "xmark", action: close)
                    .labelStyle(.iconOnly).buttonStyle(.plain)
                    .frame(width: 44, height: 44)
                    .accessibilityIdentifier("library-sidebar-close")
            }
            .padding(.horizontal, 16)
            List {
                Section {
                    route("Photos", symbol: "photo", action: .photos, id: "photos", selected: destination == .photos)
                    route("Videos", symbol: "video", action: .videos, id: "videos", selected: destination == .videos)
                    route("Albums", symbol: "rectangle.stack", action: .albums, id: "albums")
                    route("Favorites", symbol: "heart", action: .favorites, id: "favorites")
                    route("Archive", symbol: "archivebox", action: .archive, id: "archive")
                    route("Trash", symbol: "trash", action: .trash, id: "trash")
                }
                Section("Saved searches") {
                    savedSearches
                    route("Manage saved searches", symbol: "slider.horizontal.3", action: .savedSearches, id: "saved-searches")
                }
                if let sceneControl {
                    Section("Display") {
                        HStack {
                            Text("Scene grouping")
                            Spacer()
                            sceneControl
                        }
                    }
                }
            }
            .listStyle(.sidebar)
            .labelStyle(.titleAndIcon)
            .scrollContentBackground(.hidden)
        }
        // A toolbar popover can report compact even on iPad. Its source button's
        // icon-only label style and intrinsic width must not size the actual menu.
        .labelStyle(.titleAndIcon)
        .frame(width: UIDevice.current.userInterfaceIdiom == .pad ? 320 : nil,
               height: UIDevice.current.userInterfaceIdiom == .pad ? 560 : nil)
        .frame(maxWidth: UIDevice.current.userInterfaceIdiom == .pad ? 320 : .infinity,
               maxHeight: UIDevice.current.userInterfaceIdiom == .pad ? 560 : .infinity)
        .presentationDetents([.medium, .large])
        .task(id: manager.generation) { await loadPresets() }
        .onChange(of: manager.generation) { _, _ in
            presets.invalidate(); loadedOwner = nil; conversionError = nil; close()
        }
        .onDisappear { presets.invalidate() }
        .accessibilityIdentifier("library-navigation-sidebar")
    }

    private func route(_ title: String, symbol: String, action: LibrarySidebarAction, id: String, selected: Bool = false) -> some View {
        Button {
            navigate(action, manager.generation)
        } label: {
            HStack {
                Label(L10n.string(title), systemImage: symbol)
                    .labelStyle(.titleAndIcon)
                Spacer()
                if selected {
                    Image(systemName: "checkmark").accessibilityHidden(true)
                }
            }
        }
        .accessibilityIdentifier("library-sidebar-" + id)
    }

    @ViewBuilder private var savedSearches: some View {
        if presets.busy {
            ProgressView("Loading")
        } else if let error = conversionError ?? presets.error {
            Text(L10n.string(error)).font(.caption).foregroundStyle(.secondary)
            Button("Reload saved searches") { Task { await loadPresets() } }
        } else if presets.supported == false {
            Text("This server does not provide saved searches.").font(.caption).foregroundStyle(.secondary)
        } else if presets.hasFreshData, loadedOwner == manager.generation {
            if presets.presets.isEmpty {
                Text("No saved searches").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(presets.presets) { preset in
                Button {
                    guard loadedOwner == manager.generation, presets.hasFreshData else { return }
                    do {
                        let query = try NativeSearchPresetCodec.restore(preset.conditions, timeZone: .current)
                        navigate(.savedSearch(query), manager.generation)
                    } catch { conversionError = error.localizedDescription }
                } label: {
                    Label(preset.name, systemImage: "bookmark")
                        .labelStyle(.titleAndIcon)
                }
                .accessibilityIdentifier("library-sidebar-preset-" + preset.id)
            }
        }
    }

    private func loadPresets() async {
        let owner = manager.generation
        loadedOwner = nil; conversionError = nil
        await presets.load(manager: manager)
        guard !Task.isCancelled, manager.generation == owner else { return }
        loadedOwner = owner
    }
}

/// Reuses the normal collection timeline and its source policy. If the route or
/// account changes before the navigation finishes, no old collection is shown.
/// A fresh scoped reader is built from this route's source; shared opening caches
/// may outlive a management generation and must not be adopted here.
struct SidebarLibraryCollection: View {
    let owner: UUID
    let collection: LibraryAssetCollection
    let source: any TimelineReading
    let media: MediaLibraryController
    let assetDetails: any AssetDetailReading
    let navigation: NativeTabSelectionState
    let viewerPresentations: AssetViewerPresentationStore
    let tabBarTop: Binding<CGFloat>

    var body: some View {
        if media.management.generation == owner {
            LibraryCollectionTimeline(title: L10n.string(collection.rawValue), source: source, query: collection.query,
                                      separatesMedia: collection.separatesMedia, media: media, assetDetails: assetDetails,
                                      tabSelectionState: navigation, viewerPresentations: viewerPresentations,
                                      tabBarTop: tabBarTop, opening: nil)
        } else {
            ContentUnavailableView("Connection changed", systemImage: "arrow.triangle.2.circlepath",
                                   description: Text("Open the collection again from the sidebar."))
        }
    }
}
