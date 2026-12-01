import Observation
import SwiftUI

/// Selection stores only explicit taps, never copies or enumerates the whole library.
@MainActor @Observable
final class TimelineAssetSelection {
    private(set) var active = false
    private(set) var assets: [String: TimelineAssetSummary] = [:]

    private(set) var ids = Set<String>()

    func begin() {
        assets = [:]; ids = []; active = true
    }

    func cancel() {
        active = false; assets = [:]; ids = []
    }

    func toggle(_ asset: TimelineAssetSummary) {
        guard active, UUID(uuidString: asset.id) != nil else { return }
        if assets.removeValue(forKey: asset.id) == nil {
            assets[asset.id] = asset; ids.insert(asset.id)
        } else {
            ids.remove(asset.id)
        }
    }

    /// 一次手势增量只发布一次，不按每个cell反复重建整个选中ID集合。
    func apply(selected: [TimelineAssetSummary], deselected: [TimelineAssetSummary]) {
        guard active else { return }
        var next = assets, nextIDs = ids
        for asset in deselected {
            next[asset.id] = nil; nextIDs.remove(asset.id)
        }
        for asset in selected where UUID(uuidString: asset.id) != nil {
            next[asset.id] = asset; nextIDs.insert(asset.id)
        }
        assets = next; ids = nextIDs
    }
}

/// 拖选回滑只撤销离开区间的增量；原来已选择的项目由调用方恢复，不枚举全图库。
nonisolated struct TimelineDragSelectionRange {
    let anchor: Int
    private(set) var range: Range<Int>

    init(anchor: Int) {
        self.anchor = anchor; range = anchor ..< anchor
    }

    mutating func advance(to index: Int) -> (entered: [Range<Int>], exited: [Range<Int>]) {
        let next = min(anchor, index) ..< (max(anchor, index) + 1)
        let result = (Self.subtract(next, range), Self.subtract(range, next))
        range = next
        return result
    }

    private static func subtract(_ source: Range<Int>, _ other: Range<Int>) -> [Range<Int>] {
        guard !source.isEmpty else { return [] }
        guard source.overlaps(other) else { return [source] }
        var result: [Range<Int>] = []
        if source.lowerBound < other.lowerBound {
            result.append(source.lowerBound ..< other.lowerBound)
        }
        if source.upperBound > other.upperBound {
            result.append(other.upperBound ..< source.upperBound)
        }
        return result
    }
}

/// Download uses the same original-only, account-fenced queue as the detail page.
/// The confirmation is local UI state; cancelling never creates jobs or Photos items.
struct TimelineSelectionActions: View {
    let selection: TimelineAssetSelection
    let media: MediaLibraryController
    @State private var showingSourceLegend = false
    @State private var confirming = false
    @State private var snapshot: [TimelineAssetSummary] = []
    @State private var namespace: String?
    @State private var failure: String?

    var body: some View {
        HStack(spacing: 20) {
            Text("\(selection.assets.count) selected").font(.headline)
            Button { showingSourceLegend = true } label: {
                Image(systemName: "info.circle").font(.body)
            }
            .accessibilityLabel("Photo source")
            .popover(isPresented: $showingSourceLegend) {
                VStack(alignment: .leading, spacing: 16) {
                    Label { Text("Photos / iCloud") } icon: { Image(systemName: "photo.fill").foregroundStyle(.green) }
                    Label("Immich (unlinked)", systemImage: "cloud")
                    Label("Checking source", systemImage: "ellipsis")
                }
                .font(.subheadline)
                .padding(20)
                .presentationCompactAdaptation(.popover)
            }
            Spacer()
            Button {
                snapshot = selection.assets.values.sorted { $0.id < $1.id }
                namespace = media.scope?.cacheNamespace
                confirming = true
            } label: { Label("Download", systemImage: "arrow.down.circle") }
                .disabled(selection.assets.isEmpty || !media.canDownloadAssets || !media.exports.ready)
                .accessibilityIdentifier("timeline-selection-download")
        }
        .padding(16)
        .background(.regularMaterial, in: Capsule())
        .padding(.horizontal, 20)
        .confirmationDialog("Download selected items?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Download") { downloadConfirmedSelection() }
            Button("Cancel", role: .cancel) { snapshot = [] }
        } message: {
            Text("Original photos and videos will be saved to Photos. Items already in Photos will be skipped.")
        }
        .alert("Couldn’t Download", isPresented: Binding(get: { failure != nil }, set: {
            if !$0 {
                failure = nil
            }
        })) {
            Button("OK", role: .cancel) { failure = nil }
        } message: { Text(L10n.string(failure ?? "")) }
        .onChange(of: selection.active) {
            _, active in if !active {
                confirming = false; snapshot = []
            }
        }
        .accessibilityIdentifier("timeline-selection-actions")
    }

    private func downloadConfirmedSelection() {
        guard selection.active, let namespace, namespace == media.scope?.cacheNamespace else { snapshot = []; return }
        for asset in snapshot {
            media.exports.enqueue(asset: asset, tier: .original, expectedNamespace: namespace)
            if let message = media.exports.message {
                failure = message; break
            }
        }
        snapshot = []
    }
}

#if DEBUG
    extension TimelineAssetSelection {
        static func selfcheck() -> [String: Bool] {
            let asset = TimelineAssetSummary(id: UUID().uuidString, ownerID: "fixture", capturedAt: .distantPast,
                                             uploadedAt: .distantPast, localOffsetHours: 0, mediaKind: .image,
                                             durationMilliseconds: nil, aspectRatio: 1, isFavorite: false,
                                             visibility: .timeline, livePhotoVideoID: nil, stack: nil,
                                             projectionType: nil, thumbhash: nil, thumbnailRevision: .distantPast)
            let state = TimelineAssetSelection()
            state.toggle(asset)
            let inactive = state.assets.isEmpty
            state.begin(); state.toggle(asset)
            let selected = state.ids == [asset.id]
            state.toggle(asset)
            let deselected = state.assets.isEmpty && state.active
            state.toggle(asset); state.cancel()
            return ["inactiveIgnoresTaps": inactive, "explicitTapSelectsOnlyOne": selected,
                    "secondTapDeselects": deselected, "cancelReleasesSnapshot": state.assets.isEmpty && !state.active]
        }
    }
#endif
