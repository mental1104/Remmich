import AVFoundation
import SwiftUI
import Testing
import UIKit
@testable import Remmich

@Suite("Reusable viewer filmstrip", .serialized)
@MainActor
struct AssetViewerFilmstripTests {
    @Test func largeSequenceStartsNearItsSelectionAndOnlyBuildsVisibleCells() async throws {
        let assets = (0 ..< 10000).map { filmstripAsset($0) }
        let fixture = try await mount(assets: assets, selectedIndex: 8000)
        defer { fixture.close() }
        let collection = fixture.collection
        let layout = try #require(collection.collectionViewLayout as? AssetViewerFilmstripLayout)
        #expect(collection.numberOfItems(inSection: 0) == 10000)
        #expect(!collection.visibleCells.isEmpty && collection.visibleCells.count < 30)
        #expect(collection.materializedCellCount < 40)
        #expect(collection.indexPathsForVisibleItems.allSatisfy { (7990 ... 8010).contains($0.item) })
        let selected = try #require(layout.layoutAttributesForItem(at: .init(item: 8000, section: 0)))
        #expect(abs(selected.center.x - collection.contentOffset.x - collection.bounds.width / 2) < 1)
        let cell = try #require(collection.cellForItem(at: .init(item: 8001, section: 0)) as? AssetViewerFilmstripCell)
        cell.button.sendActions(for: .touchUpInside)
        #expect(fixture.selection.clickedIDs == [assets[8001].id])
    }

    @Test func sameCountReplacementsRefreshVisibleIdentitySelectionAndScale() async throws {
        let assets = (0 ..< 128).map { filmstripAsset($0) }
        let fixture = try await mount(assets: assets, selectedIndex: 64)
        defer { fixture.close() }
        let collection = fixture.collection
        let first = try #require(collection.cellForItem(at: .init(item: 64, section: 0)) as? AssetViewerFilmstripCell)
        #expect(first.key?.pixels == 88 && first.button.accessibilityTraits.contains(.selected))
        var replaced = assets
        replaced[64] = filmstripAsset(64, id: "synthetic-filmstrip-replacement", revision: Date(timeIntervalSince1970: 2))
        collection.update(fixture.input(assets: replaced, selectedIndex: 64, scale: 3, scheme: .dark))
        collection.layoutIfNeeded()
        let current = try #require(collection.cellForItem(at: .init(item: 64, section: 0)) as? AssetViewerFilmstripCell)
        #expect(current.key?.id == replaced[64].id && current.key?.revision == replaced[64].thumbnailRevision)
        #expect(current.key?.pixels == 132 && current.key?.dark == true)
        #expect(current.button.accessibilityIdentifier == "asset-viewer-filmstrip-\(replaced[64].id)")
        #expect(current.button.accessibilityTraits.contains(.button) && current.button.accessibilityTraits.contains(.selected))
        #expect(current.button.accessibilityLabel?.isEmpty == false && current.button.layer.borderWidth == 2)
        #expect(current.button.layer.borderColor == UIColor.white.cgColor)
        current.button.sendActions(for: .touchUpInside)
        #expect(fixture.selection.clickedIDs == [replaced[64].id])

        let configurations = collection.cellConfigurationCount
        collection.update(fixture.input(assets: replaced, selectedIndex: 64, scale: 3, scheme: .dark))
        collection.layoutIfNeeded()
        #expect(collection.cellConfigurationCount == configurations)
        collection.update(fixture.input(assets: replaced, selectedIndex: 66, scale: 3, scheme: .dark))
        try await waitUntil {
            guard let selected = collection.collectionViewLayout.layoutAttributesForItem(at: .init(item: 66, section: 0)) else { return false }
            return abs(selected.center.x - collection.contentOffset.x - collection.bounds.width / 2) < 1
        }
        let selected = try #require(collection.cellForItem(at: .init(item: 66, section: 0)) as? AssetViewerFilmstripCell)
        #expect(selected.button.accessibilityTraits.contains(.selected))
        #expect(!current.button.accessibilityTraits.contains(.selected))
        #expect(collection.materializedCellCount < 40)
    }

    @Test func fittingContentUsesTheWholeViewportWithoutAnAccumulatedOffset() async throws {
        let assets = (0 ..< 3).map { filmstripAsset($0) }
        let fixture = try await mount(assets: assets, selectedIndex: 2)
        defer { fixture.close() }
        let collection = fixture.collection
        let first = try #require(collection.collectionViewLayout.layoutAttributesForItem(at: .init(item: 0, section: 0)))
        let last = try #require(collection.collectionViewLayout.layoutAttributesForItem(at: .init(item: 2, section: 0)))
        #expect(abs((first.frame.minX + last.frame.maxX) / 2 - collection.bounds.midX) < 1)
        #expect(abs(collection.contentSize.width - collection.bounds.width) < 1 && abs(collection.contentOffset.x) < 1)
        collection.update(fixture.input(assets: assets, selectedIndex: 0))
        collection.layoutIfNeeded()
        #expect(abs(collection.contentOffset.x) < 1 && collection.adjustedContentInset == .zero)
    }

    @Test func missingSelectionCanAppearInASameCountReplacementWithoutAnIndexHint() async throws {
        let assets = (0 ..< 128).map { filmstripAsset($0) }
        let fixture = try await mount(assets: assets, selectedIndex: 0)
        defer { fixture.close() }
        let selectedID = "synthetic-filmstrip-late-selection", collection = fixture.collection
        func input(_ values: [TimelineAssetSummary]) -> AssetViewerFilmstripInput {
            .init(assets: values, selectedAssetID: selectedID, selectedIndex: nil, media: fixture.media,
                  displayScale: 2, colorScheme: .light, locale: Locale(identifier: "en_US"), select: { fixture.selection.clickedIDs.append($0) })
        }
        collection.update(input(assets))
        collection.layoutIfNeeded()
        #expect(abs(collection.contentOffset.x) < 1)
        var replaced = assets
        replaced[80] = filmstripAsset(80, id: selectedID)
        collection.update(input(replaced))
        try await waitUntil {
            guard let selected = collection.collectionViewLayout.layoutAttributesForItem(at: .init(item: 80, section: 0)) else { return false }
            return abs(selected.center.x - collection.contentOffset.x - collection.bounds.width / 2) < 1
        }
        let cell = try #require(collection.cellForItem(at: .init(item: 80, section: 0)) as? AssetViewerFilmstripCell)
        #expect(cell.key?.id == selectedID && cell.button.accessibilityTraits.contains(.selected))
    }

    private func mount(assets: [TimelineAssetSummary], selectedIndex: Int) async throws -> FilmstripUIKitFixture {
        try await waitUntil { UIApplication.shared.connectedScenes.contains { $0 is UIWindowScene } }
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let media = MediaLibraryController(localMediaMatches: LocalMediaMatchController(observeChanges: false),
                                           localPhotoReader: FilmstripNoPhotosReader())
        let window = UIWindow(windowScene: scene), host = UIViewController()
        window.frame = .init(x: 0, y: 0, width: 402, height: 100)
        window.rootViewController = host
        let collection = AssetViewerFilmstripCollectionView(), selection = FilmstripUIKitSelection()
        collection.frame = .init(x: 0, y: 0, width: 402, height: 52)
        host.view.addSubview(collection)
        let fixture = FilmstripUIKitFixture(window: window, collection: collection, media: media, selection: selection)
        collection.update(fixture.input(assets: assets, selectedIndex: selectedIndex))
        window.isHidden = false
        host.view.layoutIfNeeded()
        collection.layoutIfNeeded()
        try await waitUntil { !collection.visibleCells.isEmpty }
        return fixture
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0 ..< 150 {
            if condition() {
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        try #require(condition(), "Filmstrip did not reach its expected visible layout")
    }
}

@MainActor
private struct FilmstripUIKitFixture {
    let window: UIWindow
    let collection: AssetViewerFilmstripCollectionView
    let media: MediaLibraryController
    let selection: FilmstripUIKitSelection

    func input(assets: [TimelineAssetSummary], selectedIndex: Int, scale: CGFloat = 2, scheme: ColorScheme = .light) -> AssetViewerFilmstripInput {
        .init(assets: assets, selectedAssetID: assets[selectedIndex].id, selectedIndex: selectedIndex, media: media,
              displayScale: scale, colorScheme: scheme, locale: Locale(identifier: "en_US"), select: { selection.clickedIDs.append($0) })
    }

    func close() {
        collection.stop(); window.isHidden = true; window.rootViewController = nil; media.clearAll()
    }
}

@MainActor
private final class FilmstripUIKitSelection {
    var clickedIDs: [String] = []
}

/// This unconfigured media controller has no pipeline/account. No test may consult actual Photos.
@MainActor
private struct FilmstripNoPhotosReader: LocalPhotoMediaReading {
    func image(for _: LocalPhotoIdentity, targetPixels _: MediaPixelSize, validateContext _: @MainActor () throws -> Void) async throws -> UIImage? {
        Issue.record("The no-account filmstrip must not read Photos"); return nil
    }

    func playerItem(for _: LocalPhotoIdentity, validateContext _: @MainActor () throws -> Void) async throws -> AVPlayerItem? {
        Issue.record("The still filmstrip must not read a Photos video"); return nil
    }
}

private nonisolated func filmstripAsset(_ index: Int, id: String? = nil, revision: Date = .distantPast) -> TimelineAssetSummary {
    .init(id: id ?? "synthetic-filmstrip-\(index)", ownerID: "synthetic-owner", capturedAt: .distantPast,
          uploadedAt: .distantPast, localOffsetHours: 0, mediaKind: .image, durationMilliseconds: nil, aspectRatio: 1,
          isFavorite: false, visibility: .timeline, livePhotoVideoID: nil, stack: nil, projectionType: nil,
          thumbhash: nil, thumbnailRevision: revision)
}
