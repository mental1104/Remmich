import Combine
import CoreGraphics
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import Remmich

@Suite("Timeline semantic zoom", .serialized)
struct TimelineSemanticZoomTests {
    @Test func memoryLaneUsesTheLargestAvailableTopSafeArea() {
        #expect(TimelineMemoryLaneSafeArea.topInset(proposed: 0, window: 62) == 62)
        #expect(TimelineMemoryLaneSafeArea.topInset(proposed: 59, window: 0) == 59)
        #expect(TimelineMemoryLaneSafeArea.topInset(proposed: 24, window: 59) == 59)
    }

    @Test func pushedStickyHeaderOpacityTracksDistanceAboveStickyLine() {
        let frames = [
            CGRect(x: 0, y: 0, width: 402, height: 36),
            CGRect(x: 0, y: 200, width: 402, height: 36),
        ]
        let headers = [0, 1]

        #expect(TimelinePinnedDayHeaderGeometry.opacity(at: 0, frames: frames, headers: headers, top: 164) == 1)
        #expect(TimelinePinnedDayHeaderGeometry.opacity(at: 0, frames: frames, headers: headers, top: 176) == 0.5)
        #expect(TimelinePinnedDayHeaderGeometry.opacity(at: 0, frames: frames, headers: headers, top: 188) == 0)
        #expect(TimelinePinnedDayHeaderGeometry.opacity(at: 1, frames: frames, headers: headers, top: 188) == 1)
        #expect(TimelinePinnedDayHeaderGeometry.opacity(at: 1, frames: frames, headers: headers, top: 200) == 1)
    }

    @Test func stickyHeaderBackgroundTracksDistanceOnBothSidesOfHandoff() {
        let frames = [
            CGRect(x: 0, y: 0, width: 402, height: 36),
            CGRect(x: 0, y: 200, width: 402, height: 36),
        ]
        let headers = [0, 1]

        #expect(TimelinePinnedDayHeaderGeometry.backgroundOpacity(
            at: 0, frames: frames, headers: headers, top: 164
        ) == 1)
        #expect(TimelinePinnedDayHeaderGeometry.backgroundOpacity(
            at: 0, frames: frames, headers: headers, top: 176
        ) == 0.5)
        let incoming = TimelinePinnedDayHeaderGeometry.backgroundOpacity(
            at: 1, frames: frames, headers: headers, top: 176
        )
        #expect(abs(incoming - 1.0 / 3.0) < 0.001)
        #expect(TimelinePinnedDayHeaderGeometry.backgroundOpacity(
            at: 1, frames: frames, headers: headers, top: 200
        ) == 1)
    }

    @Test func transitionCoverageKeepsVisibleSourcesAndBoundsOverscanWork() {
        let catalog = TimelineSemanticCatalog(assets: (0 ..< 900).map {
            asset(String(format: "%04d", $0), "2027-01-01T12:00:00Z")
        })
        let projection = TimelineSemanticProjection.build(
            catalog: catalog,
            scale: .natural,
            focusAssetIndex: 450,
            size: CGSize(width: 402, height: 874),
            isPhone: true,
            dark: true
        )
        let viewport = CGRect(x: 0, y: projection.height / 2 - 437, width: 402, height: 874)
        let indexes = TimelineSemanticTransitionPolicy.sourceIndexes(
            items: projection.items,
            viewport: viewport,
            focus: CGPoint(x: viewport.midX, y: viewport.midY)
        )
        let visible = Set(projection.items.indices.filter {
            !projection.items[$0].isHeader && projection.items[$0].frame.intersects(viewport)
        })
        #expect(visible.isSubset(of: Set(indexes)))
        #expect(indexes.count <= max(TimelineSemanticTransitionPolicy.sourceLimit, visible.count))
        let warmIndexes = TimelineSemanticTransitionPolicy.warmIndexes(
            items: projection.items,
            area: viewport.insetBy(dx: 0, dy: -viewport.height * 0.25),
            focus: CGPoint(x: viewport.midX, y: viewport.midY)
        )
        #expect(visible.isSubset(of: Set(warmIndexes)))
        #expect(warmIndexes.count <= TimelineSemanticTransitionPolicy.warmLimit)
    }

    @Test @MainActor func hostedTransitionMovesWithoutRelayingOutItsContent() {
        let destination = CGRect(x: 42, y: 170, width: 280, height: 190)
        let source = CGRect(x: 155, y: 610, width: 90, height: 130)
        let hostedView = UIView(frame: destination)

        hostedView.layer.setAffineTransform(TimelineSemanticCollectionController.transitionTransform(from: destination, to: source))
        #expect(hostedView.bounds.size == destination.size)
        #expect(abs(hostedView.frame.minX - source.minX) < 0.01)
        #expect(abs(hostedView.frame.minY - source.minY) < 0.01)
        #expect(abs(hostedView.frame.width - source.width) < 0.01)
        #expect(abs(hostedView.frame.height - source.height) < 0.01)

        hostedView.layer.setAffineTransform(TimelineSemanticCollectionController.transitionTransform(from: destination, to: destination))
        #expect(hostedView.frame == destination)
        #expect(hostedView.bounds.size == destination.size)
    }

    @Test @MainActor func assetLayoutPinchCarriesEachDateHeaderOnceWithoutScalingIt() throws {
        let assets = (0 ..< 25).map { asset("first-\($0)", "2027-01-01T12:00:00Z") }
            + (0 ..< 25).map { asset("second-\($0)", "2027-01-02T12:00:00Z") }
        let controller = TimelineSemanticCollectionController()
        controller.update(TimelineSemanticCollectionView(
            catalog: TimelineSemanticCatalog(assets: assets), revision: 1, scale: .square,
            media: MediaLibraryController(), namespace: nil, bottomClearance: 96,
            runtime: TimelineSemanticRuntime(), latestRequest: 0, isActive: true,
            hiddenThumbnailID: nil, hiddenLivePhotoID: nil, selectAsset: { _, _ in }, selectGroup: { _, _ in },
            scaleChanged: { _ in }, scrolled: { _, _, _ in }, visibleAssetsChanged: { _, _, _ in }, refresh: {}
        ))
        controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()

        controller.changeScale(coarser: true)

        let surface = try #require(controller.view.subviews.last)
        let headers = surface.subviews.filter { $0.accessibilityIdentifier?.hasPrefix("semantic-zoom-header:") == true }
        #expect(!headers.isEmpty)
        #expect(Set(headers.compactMap(\.accessibilityIdentifier)).count == headers.count)
        #expect(headers.allSatisfy { abs($0.bounds.height - 36) < 0.5 })
        let collection = try #require(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        var compared = 0
        for view in headers {
            let header = try #require(view as? TimelineSemanticCollectionCell)
            #expect(header.layer.affineTransform().isIdentity)
            let nodeID = try #require(header.accessibilityIdentifier?.replacingOccurrences(of: "semantic-zoom-header:", with: ""))
            guard let steady = collection.visibleCells.compactMap({ $0 as? TimelineSemanticCollectionCell })
                .first(where: { $0.nodeID == nodeID }) else { continue }
            #expect(header.frame == collection.convert(steady.frame, to: surface))
            header.layoutIfNeeded()
            steady.layoutIfNeeded()
            let transitionLabels = header.contentView.subviews.compactMap { $0 as? UILabel }
            let steadyLabels = steady.contentView.subviews.compactMap { $0 as? UILabel }
            #expect(transitionLabels.count == 2)
            for (moving, resting) in zip(transitionLabels, steadyLabels) {
                #expect(moving.text == resting.text)
                #expect(moving.frame == resting.frame)
                #expect(moving.font == resting.font)
                #expect(moving.alpha == resting.alpha)
            }
            compared += 1
        }
        #expect(compared > 0)
        controller.stop()
    }

    @Test(arguments: [false, true])
    @MainActor func assetOverlaysStayVisibleAndUnscaledDuringLayoutPinch(video: Bool) throws {
        let assets = (0 ..< 25).map { index in
            TimelineAssetSummary(id: "overlay-\(index)", ownerID: "owner", capturedAt: date("2027-01-01T12:00:00Z"),
                                 uploadedAt: date("2027-01-01T12:00:00Z"), localOffsetHours: 0,
                                 mediaKind: video ? .video : .image, durationMilliseconds: video ? 12000 : nil,
                                 aspectRatio: 1.5, isFavorite: false, visibility: .timeline,
                                 livePhotoVideoID: video ? nil : "motion-\(index)", stack: nil, projectionType: nil,
                                 thumbhash: nil, thumbnailRevision: .distantPast)
        }
        let controller = TimelineSemanticCollectionController()
        controller.update(TimelineSemanticCollectionView(
            catalog: TimelineSemanticCatalog(assets: assets), revision: 1, scale: .square,
            media: MediaLibraryController(), namespace: nil, bottomClearance: 96,
            runtime: TimelineSemanticRuntime(), latestRequest: 0, isActive: true,
            hiddenThumbnailID: nil, hiddenLivePhotoID: nil, selectAsset: { _, _ in }, selectGroup: { _, _ in },
            scaleChanged: { _ in }, scrolled: { _, _, _ in }, visibleAssetsChanged: { _, _, _ in }, refresh: {}
        ))
        controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        let collection = try #require(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        let sourceIDs = Set(collection.visibleCells.compactMap { ($0 as? TimelineSemanticCollectionCell)?.coverAssetID })
        let pinch = SemanticTestPinch()
        pinch.point = CGPoint(x: 201, y: 437)
        pinch.testState = .began
        controller.perform(NSSelectorFromString("pinched:"), with: pinch)
        for magnification in [0.95, 0.85] {
            pinch.testState = .changed
            pinch.scale = magnification
            controller.perform(NSSelectorFromString("pinched:"), with: pinch)
            let surface = try #require(controller.view.subviews.last)
            let mediaSurface = try #require(surface.subviews.first { $0.accessibilityIdentifier == "semantic-zoom-media" })
            let overlays = mediaSurface.subviews.filter { $0.accessibilityIdentifier?.hasPrefix("semantic-zoom-overlay:") == true }
            #expect(!overlays.isEmpty)
            #expect(overlays.allSatisfy { $0.layer.affineTransform().isIdentity })
            let carried = overlays.filter { overlay in
                guard let id = overlay.accessibilityIdentifier?.replacingOccurrences(of: "semantic-zoom-overlay:", with: "") else { return false }
                return sourceIDs.contains(id)
            }
            #expect(!carried.isEmpty)
            #expect(carried.allSatisfy { $0.alpha == 1 })
        }
        controller.stop()
    }

    @Test(arguments: [false, true], [false, true])
    @MainActor func dateHeadersStayAboveTheMediaFadeUntilNativeHandoff(coarser: Bool, interrupted: Bool) throws {
        let assets = (0 ..< 25).map { asset("first-\($0)", "2027-01-01T12:00:00Z") }
            + (0 ..< 25).map { asset("second-\($0)", "2027-01-02T12:00:00Z") }
        let controller = TimelineSemanticCollectionController()
        defer { controller.stop() }
        controller.update(TimelineSemanticCollectionView(
            catalog: TimelineSemanticCatalog(assets: assets), revision: 1, scale: coarser ? .square : .natural,
            media: MediaLibraryController(), namespace: nil, bottomClearance: 96, topClearance: 90,
            pinnedHeaderTopClearance: 90, runtime: TimelineSemanticRuntime(), latestRequest: 0, isActive: true,
            hiddenThumbnailID: nil, hiddenLivePhotoID: nil, selectAsset: { _, _ in }, selectGroup: { _, _ in },
            scaleChanged: { _ in }, scrolled: { _, _, _ in }, visibleAssetsChanged: { _, _, _ in }, refresh: {}
        ))
        controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        let collection = try #require(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        collection.contentOffset.y = 120
        collection.layoutIfNeeded()
        let sourceIDs = Set(collection.visibleCells.compactMap { ($0 as? TimelineSemanticCollectionCell)?.nodeID })
        let pinch = SemanticTestPinch()
        pinch.point = CGPoint(x: 201, y: 437)
        pinch.testState = .began
        controller.perform(NSSelectorFromString("pinched:"), with: pinch)
        pinch.testState = .changed
        pinch.scale = coarser ? 0.95 : 1.05
        controller.perform(NSSelectorFromString("pinched:"), with: pinch)
        let surface = try #require(controller.view.subviews.last)
        let mediaSurface = try #require(surface.subviews.first { $0.accessibilityIdentifier == "semantic-zoom-media" })
        let headers = surface.subviews.compactMap { $0 as? TimelineSemanticCollectionCell }
            .filter { $0.nodeID.map(sourceIDs.contains) == true }
        #expect(!headers.isEmpty)
        #expect(surface.subviews.first === mediaSurface)
        pinch.testState = .cancelled
        controller.perform(NSSelectorFromString("pinched:"), with: pinch)
        // Drive the two actual animation phases in the same main-actor turn.
        // A target alpha is not a phase signal: it stays zero after cleanup.
        let settling = try #require(controller.animator)
        settling.stopAnimation(false)
        #expect(settling.state == .stopped)
        settling.finishAnimation(at: .end)
        let fade = try #require(controller.animator)
        #expect(fade !== settling)
        fade.pauseAnimation()

        #expect(surface.superview === controller.view)
        #expect(surface.alpha == 1)
        #expect(mediaSurface.alpha == 0)
        #expect(headers.allSatisfy { !$0.isHidden && $0.alpha == 1 })
        let nativeHeaders = collection.visibleCells.compactMap { $0 as? TimelineSemanticCollectionCell }
            .filter { cell in headers.contains { $0.nodeID == cell.nodeID } }
        #expect(!nativeHeaders.isEmpty)
        #expect(nativeHeaders.allSatisfy { $0.alpha == 1 && $0.contentView.isHidden })
        for header in headers {
            let native = try #require(nativeHeaders.first { $0.nodeID == header.nodeID })
            let frame = collection.convert(native.frame, to: surface)
            #expect(abs(header.frame.minY - frame.minY) < 0.5)
        }
        if interrupted {
            controller.stop()
        } else {
            fade.stopAnimation(false)
            #expect(fade.state == .stopped)
            fade.finishAnimation(at: .end)
        }
        #expect(surface.superview == nil)
        #expect(nativeHeaders.allSatisfy { $0.alpha == 1 && !$0.contentView.isHidden })
        #expect(controller.animator == nil)
    }

    @Test @MainActor func headerMaterialsKeepOpaqueAncestorsAndMaskTheirCoverage() throws {
        let cell = TimelineSemanticCollectionCell(frame: CGRect(x: 0, y: 0, width: 402, height: 36))
        cell.setHeaderContent(title: "October 31, 2026", count: "426 items", naturalY: 0, pinned: true)
        cell.layoutIfNeeded()
        let materials = cell.contentView.subviews.compactMap { $0 as? UIVisualEffectView }
        #expect(materials.count == 2)
        for opacity in [CGFloat(0), 0.5, 1] {
            cell.setHeaderBackgroundOpacity(opacity)
            for material in materials {
                #expect(material.alpha == 1)
                let mask = try #require(material.mask)
                #expect(mask.frame == material.bounds)
                let color = try #require(mask.backgroundColor)
                #expect(abs(color.cgColor.alpha - opacity * 0.72) < 0.001)
                var ancestor = material.superview
                while let view = ancestor {
                    #expect(view.alpha == 1)
                    ancestor = view.superview
                }
            }
        }
        cell.setPresentationVisible(false)
        #expect(cell.alpha == 1)
        #expect(cell.contentView.isHidden)
        cell.setPresentationVisible(true)
        #expect(cell.alpha == 1)
        #expect(!cell.contentView.isHidden)
        cell.frame.size.width = 874
        cell.setNeedsLayout()
        cell.layoutIfNeeded()
        for material in materials {
            material.layoutIfNeeded()
            #expect(material.mask?.frame == material.bounds)
        }
        cell.setPresentationVisible(false)
        let parent = UIViewController()
        cell.setHostedContent(Text("Asset"), parent: parent)
        cell.setPresentationVisible(true)
        #expect(!cell.contentView.isHidden)
        cell.setHeaderContent(title: "October 31, 2026", count: "426 items", naturalY: 0, pinned: true)
        cell.setHeaderBackgroundOpacity(1)
        cell.setPresentationVisible(true)
        #expect(cell.alpha == 1 && !cell.contentView.isHidden)
        #expect(materials.allSatisfy { $0.alpha == 1 })
    }

    @Test @MainActor func dayHeaderPinsAtReadableTopAndNextDayPushesItAway() throws {
        let assets = (0 ..< 50).map { asset("first-\($0)", "2027-01-01T12:00:00Z") }
            + (0 ..< 50).map { asset("second-\($0)", "2027-01-02T12:00:00Z") }
        let catalog = TimelineSemanticCatalog(assets: assets)
        let controller = TimelineSemanticCollectionController()
        var input = TimelineSemanticCollectionView(
            catalog: catalog, revision: 1, scale: .natural,
            media: MediaLibraryController(), namespace: nil, bottomClearance: 96, topClearance: 90,
            pinnedHeaderTopClearance: 90,
            runtime: TimelineSemanticRuntime(), latestRequest: 0, isActive: true,
            hiddenThumbnailID: nil, hiddenLivePhotoID: nil, selectAsset: { _, _ in }, selectGroup: { _, _ in },
            scaleChanged: { _ in }, scrolled: { _, _, _ in }, visibleAssetsChanged: { _, _, _ in }, refresh: {}
        )
        controller.update(input)
        controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()

        let collection = try #require(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        collection.contentOffset.y = -90
        collection.layoutIfNeeded()
        let first = IndexPath(item: 0, section: 0)
        let normalCell = try #require(collection.cellForItem(at: first) as? TimelineSemanticCollectionCell)
        #expect(!normalCell.isPinnedHeader)
        #expect(normalCell.hasContent)
        normalCell.layoutIfNeeded()
        let headerLabels = normalCell.contentView.subviews.compactMap { $0 as? UILabel }
        let headerMaterials = normalCell.contentView.subviews.compactMap { $0 as? UIVisualEffectView }
        #expect(headerLabels.count == 2)
        #expect(headerMaterials.count == 2)
        for label in headerLabels {
            let material = try #require(headerMaterials.min {
                abs($0.frame.midX - label.frame.midX) < abs($1.frame.midX - label.frame.midX)
            })
            #expect(abs(material.frame.midX - label.frame.midX) < 0.5)
            #expect(abs(material.frame.midY - label.frame.midY) < 0.5)
        }
        let second = try #require((0 ..< collection.numberOfItems(inSection: 0)).first { index in
            index > 0 && collection.collectionViewLayout.layoutAttributesForItem(at: IndexPath(item: index, section: 0))?.frame.height == 36
        })
        let secondPath = IndexPath(item: second, section: 0)
        let secondY = try #require(collection.collectionViewLayout.layoutAttributesForItem(at: secondPath)).frame.minY

        collection.contentOffset.y = 200
        collection.layoutIfNeeded()
        let pinned = try #require(collection.collectionViewLayout.layoutAttributesForItem(at: first))
        #expect(abs(pinned.frame.minY - (collection.contentOffset.y + 90)) < 0.5)
        #expect(collection.collectionViewLayout.layoutAttributesForElements(in: collection.bounds)?
            .contains(where: { $0.indexPath == first }) == true)
        let pinnedCell = try #require(collection.cellForItem(at: first) as? TimelineSemanticCollectionCell)
        #expect(abs(pinnedCell.frame.minY - pinned.frame.minY) < 0.5)
        #expect(pinnedCell.isPinnedHeader)

        collection.contentOffset.y = secondY - 90 - 20
        collection.layoutIfNeeded()
        let pushed = try #require(collection.collectionViewLayout.layoutAttributesForItem(at: first))
        #expect(abs(pushed.frame.minY - (secondY - 36)) < 0.5)
        #expect(abs(pinnedCell.frame.minY - pushed.frame.minY) < 0.5)

        collection.contentOffset.y = secondY - 90 + 5
        collection.layoutIfNeeded()
        let next = try #require(collection.collectionViewLayout.layoutAttributesForItem(at: secondPath))
        #expect(abs(next.frame.minY - (collection.contentOffset.y + 90)) < 0.5)

        collection.contentOffset.y = 200
        input.pinnedHeaderTopClearance = 55
        let offset = collection.contentOffset.y
        let installCount = controller.installationCount
        controller.update(input)
        collection.layoutIfNeeded()
        let raised = try #require(collection.collectionViewLayout.layoutAttributesForItem(at: first))
        #expect(abs(raised.frame.minY - (collection.contentOffset.y + 55)) < 0.5)
        #expect(collection.contentOffset.y == offset)
        #expect(collection.contentInset.top == 90)
        #expect(controller.installationCount == installCount)
        collection.contentOffset.y = -90
        collection.layoutIfNeeded()
        let normalAgain = try #require(collection.cellForItem(at: first) as? TimelineSemanticCollectionCell)
        #expect(!normalAgain.isPinnedHeader)
        controller.stop()
    }

    @Test func groupedResidencyDoesNotExpandRepresentativesIntoTimelinePages() {
        let visible = (0 ..< 140).map { asset("visible-\($0)", "2027-01-01T12:00:00Z") }
        let plan = TimelineSemanticResidencyPolicy.groupedPlan(visibleAssets: visible + visible.prefix(8))
        #expect(plan.newestAssets.isEmpty)
        #expect(plan.prefetchAssets.isEmpty)
        #expect(plan.viewportAssets.count == TimelineSemanticResidencyPolicy.groupedAssetLimit)
        #expect(Set(plan.viewportAssets.map(\.id)).count == plan.viewportAssets.count)
    }

    @Test @MainActor func hostedCellNeutralizesSystemBarsAtTheHostingBoundary() async throws {
        var measured = CGSize.zero
        let size = CGSize(width: 74, height: 122)
        let parent = UIViewController()
        let cell = TimelineSemanticCollectionCell(frame: CGRect(origin: .zero, size: size))
        cell.setHostedContent(
            GeometryReader { _ in
                Color.clear.onGeometryChange(for: CGSize.self) { $0.size } action: { measured = $0 }
            },
            parent: parent
        )
        parent.additionalSafeAreaInsets = UIEdgeInsets(top: 40, left: 0, bottom: 45, right: 0)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = parent
        parent.view.addSubview(cell)
        window.isHidden = false
        defer { window.isHidden = true }
        parent.view.setNeedsLayout()
        parent.view.layoutIfNeeded()
        cell.setNeedsLayout()
        cell.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(50))
        #expect(cell.hostedSafeAreaRegions == [])
        #expect(cell.hostedViewFrame == cell.contentView.bounds)
        #expect(cell.clipsToBounds)
        #expect(cell.contentView.clipsToBounds)
        #expect(cell.hostedViewClipsToBounds)
        #expect(measured == size)
    }

    @Test @MainActor func hostedAssetKeepsItsTapPathAlongsideNativePinch() throws {
        let catalog = TimelineSemanticCatalog(assets: (0 ..< 60).map { asset(String(format: "%03d", $0), "2027-01-01T12:00:00Z") })
        let controller = TimelineSemanticCollectionController()
        var selected: [String] = []
        var committed: [TimelineSemanticScale] = []
        controller.update(TimelineSemanticCollectionView(
            catalog: catalog, revision: 1, scale: .natural, media: MediaLibraryController(), namespace: nil,
            bottomClearance: 96, runtime: TimelineSemanticRuntime(), latestRequest: 0, isActive: true,
            hiddenThumbnailID: nil, hiddenLivePhotoID: nil,
            selectAsset: { asset, _ in selected.append(asset.id) }, selectGroup: { _, _ in },
            scaleChanged: { committed.append($0) }, scrolled: { _, _, _ in }, visibleAssetsChanged: { _, _, _ in }, refresh: {}
        ))
        controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        let collection = try #require(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        let source = try #require(collection.dataSource as? UICollectionViewDiffableDataSource<Int, String>)
        let path = try #require(collection.indexPathsForVisibleItems.first { source.itemIdentifier(for: $0)?.hasPrefix("header:") == false })
        let cell = try #require(collection.cellForItem(at: path))
        #expect(cell.contentView.isUserInteractionEnabled)
        #expect(cell.contentConfiguration == nil)
        let hostedCell = try #require(cell as? TimelineSemanticCollectionCell)
        #expect(hostedCell.hasContent)
        #expect(hostedCell.hostedSafeAreaRegions == [])
        controller.collectionView(collection, didSelectItemAt: path)
        // Asset selection remains owned by the hosted SwiftUI Button. The
        // collection delegate must not create a duplicate presentation.
        #expect(selected.isEmpty)
        let nativePinch = try #require(collection.gestureRecognizers?.first { $0.name == "timeline-semantic-pinch" })
        #expect(controller.gestureRecognizer(nativePinch, shouldRecognizeSimultaneouslyWith: collection.panGestureRecognizer))
        let pinch = SemanticTestPinch()
        pinch.point = CGPoint(x: collection.bounds.midX, y: collection.bounds.midY)
        pinch.testState = .began
        controller.perform(NSSelectorFromString("pinched:"), with: pinch)
        pinch.testState = .changed
        pinch.scale = 0.65
        controller.perform(NSSelectorFromString("pinched:"), with: pinch)
        pinch.testState = .ended
        controller.perform(NSSelectorFromString("pinched:"), with: pinch)
        #expect(committed == [.day])
        controller.stop()
    }

    @Test func crossMonthWeekOverlapsBothMonthsWithoutDuplicatingAssets() throws {
        let catalog = TimelineSemanticCatalog(assets: [asset("dec", "2026-12-31T12:00:00Z"), asset("jan", "2027-01-01T12:00:00Z")])
        let week = try #require(catalog.groups[.week]?.first)
        #expect(catalog.groups[.week]?.count == 1)
        #expect(week.assets == 0 ..< 2)
        #expect(catalog.overlapping(week.assets, scale: .month) == 0 ..< 2)
        #expect(try catalog.index(containing: #require(catalog.assetIndexes["dec"]), scale: .month) == 0)
        #expect(try catalog.index(containing: #require(catalog.assetIndexes["jan"]), scale: .month) == 1)
    }

    @Test func reversingBeforeReleaseDoesNotCommit() {
        var gesture = TimelineSemanticZoomGesture()
        gesture.update(magnification: 0.6)
        #expect(gesture.progress == 1)
        gesture.update(magnification: 0.99)
        #expect(gesture.progress < 0.03)
        #expect(!gesture.commits(magnification: 0.99))
        gesture.update(magnification: 1.5)
        #expect(gesture.coarser == true)
        #expect(gesture.progress == 0)
        #expect(!gesture.commits(magnification: 1.5))
    }

    @Test func gestureRetainsDeliberateThresholds() {
        var inward = TimelineSemanticZoomGesture()
        inward.update(magnification: 0.9)
        #expect(!inward.commits(magnification: 0.79))
        #expect(inward.commits(magnification: 0.78))
        var outward = TimelineSemanticZoomGesture()
        outward.update(magnification: 1.1)
        #expect(!outward.commits(magnification: 1.27))
        #expect(outward.commits(magnification: 1.28))
        #expect(TimelineSemanticScale.square.adjacent(coarser: false) == nil)
        #expect(TimelineSemanticScale.year.adjacent(coarser: true) == nil)
    }

    @Test func collectionPinchStaysInTheAssetLayouts() {
        #expect(TimelineSemanticScale.square.adjacent(coarser: true, includesDateCards: false) == .natural)
        #expect(TimelineSemanticScale.natural.adjacent(coarser: false, includesDateCards: false) == .square)
        #expect(TimelineSemanticScale.natural.adjacent(coarser: true, includesDateCards: false) == nil)
        #expect(TimelineSemanticScale.natural.adjacent(coarser: true) == .day)
    }

    @Test func localProjectionIncludesFocusAndLeavesContinuationAtBothEnds() {
        let start = date("2020-01-01T12:00:00Z")
        let assets = (0 ..< 1200).map { i in
            var item = asset("asset-\(i)", "2020-01-01T12:00:00Z")
            item = TimelineAssetSummary(id: item.id, ownerID: item.ownerID,
                                        capturedAt: start.addingTimeInterval(Double(i) * 86400), uploadedAt: start,
                                        localOffsetHours: 0, mediaKind: .image, durationMilliseconds: nil, aspectRatio: 1,
                                        isFavorite: false, visibility: .timeline, livePhotoVideoID: nil,
                                        stack: nil, projectionType: nil, thumbhash: nil, thumbnailRevision: start)
            return item
        }
        let catalog = TimelineSemanticCatalog(assets: assets)
        for scale in [TimelineSemanticScale.natural, .day, .week] {
            let projection = TimelineSemanticProjection.build(catalog: catalog, scale: scale, focusAssetIndex: 600,
                                                              size: CGSize(width: 402, height: 874), isPhone: true, dark: true)
            #expect(projection.nodeRange.lowerBound > 0)
            #expect(projection.nodeRange.upperBound < catalog.count(at: scale))
            #expect(projection.items.contains { !$0.isHeader && $0.assetRange.contains(600) })
            #expect(projection.items.allSatisfy { $0.frame.minX >= 0 && $0.frame.maxX <= 402.5 })
        }
    }

    @Test func assetRowsKeepNewestOnLeftAtBottom() {
        let catalog = TimelineSemanticCatalog(assets: (0 ..< 7).map { asset("\($0)", "2027-01-01T12:00:00Z") })
        let projection = TimelineSemanticProjection.build(catalog: catalog, scale: .square, focusAssetIndex: 6,
                                                          size: CGSize(width: 402, height: 874), isPhone: true, dark: true)
        let frames = projection.items.filter { !$0.isHeader }.sorted {
            $0.frame.minY == $1.frame.minY ? $0.frame.minX < $1.frame.minX : $0.frame.minY > $1.frame.minY
        }
        #expect(frames.first?.id == "6")
        #expect(frames[1].id == "5")
    }

    @Test(arguments: [TimelineSemanticScale.square, .natural], [false, true])
    func bothAssetDensitiesUseSquareCells(scale: TimelineSemanticScale, dark: Bool) {
        let catalog = TimelineSemanticCatalog(assets: (0 ..< 60).map { asset("\($0)", "2027-01-01T12:00:00Z") })
        for (size, isPhone) in [(CGSize(width: 402, height: 874), true), (CGSize(width: 1194, height: 834), false)] {
            let projection = TimelineSemanticProjection.build(catalog: catalog, scale: scale, focusAssetIndex: 30,
                                                              size: size, isPhone: isPhone, dark: dark)
            let photos = projection.items.filter { !$0.isHeader }
            #expect(!photos.isEmpty)
            #expect(photos.allSatisfy { abs($0.frame.width - $0.frame.height) < 0.001 })
        }
    }

    @Test func growingWindowPreservesCellColumnsAndRelativeFrames() throws {
        let catalog = TimelineSemanticCatalog(assets: (0 ..< 900).map { asset(String(format: "%04d", $0), "2027-01-01T12:00:00Z") })
        for scale in [TimelineSemanticScale.square, .natural] {
            let initial = TimelineSemanticProjection.build(catalog: catalog, scale: scale, focusAssetIndex: 450,
                                                           size: CGSize(width: 402, height: 874), isPhone: true, dark: true,
                                                           requestedRange: 333 ..< 567)
            let expanded = TimelineSemanticProjection.build(catalog: catalog, scale: scale, focusAssetIndex: 450,
                                                            size: CGSize(width: 402, height: 874), isPhone: true, dark: true,
                                                            requestedRange: 155 ..< 740)
            let original = initial.items.filter { !$0.isHeader }
            let frames = Dictionary(uniqueKeysWithValues: expanded.items.filter { !$0.isHeader }.map { ($0.id, $0.frame) })
            let reference = try #require(original.first)
            let delta = try #require(frames[reference.id]).minY - reference.frame.minY
            for item in original {
                let frame = try #require(frames[item.id])
                #expect(frame.minX == item.frame.minX)
                #expect(abs(frame.minY - item.frame.minY - delta) < 0.01)
            }
        }
    }

    @Test(arguments: [TimelineSemanticScale.day, .week, .month, .year], [false, true])
    @MainActor func rootReturnUsesVisitedAssetOrPreGroupingViewport(groupedScale: TimelineSemanticScale, visited: Bool) throws {
        let catalog = TimelineSemanticCatalog(assets: (0 ..< 300).map {
            asset(String(format: "%03d", $0), String(format: "2027-01-%02dT12:00:00Z", $0 / 10 + 1))
        })
        let controller = TimelineSemanticCollectionController()
        defer { controller.stop() }
        let media = MediaLibraryController()
        let runtime = TimelineSemanticRuntime()
        func input(_ scale: TimelineSemanticScale, active: Bool = true) -> TimelineSemanticCollectionView {
            .init(catalog: catalog, revision: 1, scale: scale, media: media, namespace: nil,
                  bottomClearance: 96, topClearance: 64, runtime: runtime, latestRequest: 0, isActive: active,
                  hiddenThumbnailID: nil, hiddenLivePhotoID: nil, selectAsset: { _, _ in }, selectGroup: { _, _ in },
                  scaleChanged: { _ in }, scrolled: { _, _, _ in }, visibleAssetsChanged: { _, _, _ in }, refresh: {})
        }
        controller.update(input(.square))
        controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        let collection = try #require(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        collection.setContentOffset(CGPoint(x: 0, y: collection.contentSize.height * 0.35), animated: false)
        collection.layoutIfNeeded()
        let originalOffset = collection.contentOffset.y
        controller.update(input(groupedScale))
        if visited {
            // A child date view hides the grouped list; normal Back reveals it.
            controller.update(input(groupedScale, active: false))
            controller.update(input(groupedScale))
        }
        let selectedID = catalog.assets[200].id
        controller.prepareRootReturn(assetID: visited ? selectedID : nil)
        controller.update(input(.square))
        collection.layoutIfNeeded()
        if visited {
            let dataSource = try #require(collection.dataSource as? UICollectionViewDiffableDataSource<Int, String>)
            let path = try #require(dataSource.indexPath(for: selectedID))
            let frame = try #require(collection.collectionViewLayout.layoutAttributesForItem(at: path)).frame
            #expect(abs(frame.midY - collection.bounds.midY) < 1)
        } else {
            #expect(abs(collection.contentOffset.y - originalOffset) < 1)
        }
        let returnedOffset = collection.contentOffset.y
        controller.update(input(groupedScale))
        controller.prepareRootReturn(assetID: nil)
        controller.update(input(.square))
        #expect(abs(collection.contentOffset.y - returnedOffset) < 1)
        // Compact date tabs leave the root collection at its asset scale.
        // They must share its bookmark and restore it when the root reactivates.
        runtime.controller = controller
        runtime.beginGrouping()
        controller.update(input(.square, active: false))
        runtime.lastVisitedAssetID = visited ? selectedID : nil
        runtime.prepareRootReturn()
        controller.update(input(.square))
        #expect(abs(collection.contentOffset.y - returnedOffset) < 1)
        #expect(runtime.lastVisitedAssetID == nil)
    }

    @Test(arguments: [false, true])
    @MainActor func completingOpeningPhotosKeepsVisibleTilesInPlace(atOpeningTop: Bool) throws {
        let assets = (0 ..< 300).map {
            asset(String(format: "%03d", $0), String(format: "2027-01-%02dT12:00:00Z", $0 / 10 + 1))
        }
        let controller = TimelineSemanticCollectionController()
        defer { controller.stop() }
        let media = MediaLibraryController()
        let runtime = TimelineSemanticRuntime()
        func input(opening: Bool) -> TimelineSemanticCollectionView {
            .init(catalog: TimelineSemanticCatalog(assets: opening ? Array(assets.suffix(103)) : assets),
                  revision: 1, scale: .square, media: media, namespace: nil,
                  bottomClearance: 96, topClearance: 64, runtime: runtime, latestRequest: 0,
                  isActive: true, isOpeningWindow: opening, hiddenThumbnailID: nil, hiddenLivePhotoID: nil,
                  selectAsset: { _, _ in }, selectGroup: { _, _ in }, scaleChanged: { _ in },
                  scrolled: { _, _, _ in }, visibleAssetsChanged: { _, _, _ in }, refresh: {})
        }
        controller.update(input(opening: true))
        controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        let collection = try #require(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        let dataSource = try #require(collection.dataSource as? UICollectionViewDiffableDataSource<Int, String>)
        if atOpeningTop {
            collection.contentOffset.y = -64
            collection.layoutIfNeeded()
        }
        let before = collection.indexPathsForVisibleItems.compactMap { path -> (String, CGRect)? in
            guard let id = dataSource.itemIdentifier(for: path), !id.hasPrefix("header:"),
                  let cell = collection.cellForItem(at: path) else { return nil }
            return (id, cell.frame.offsetBy(dx: 0, dy: -collection.contentOffset.y))
        }
        #expect(!before.isEmpty)
        controller.update(input(opening: false))
        collection.layoutIfNeeded()
        for (id, oldFrame) in before {
            let path = try #require(dataSource.indexPath(for: id))
            let frame = try #require(collection.collectionViewLayout.layoutAttributesForItem(at: path)).frame
            #expect(abs(frame.minY - collection.contentOffset.y - oldFrame.minY) < 1)
            #expect(frame.minX == oldFrame.minX)
        }
    }

    @Test @MainActor func browsingPositionSurvivesControllerReplacementWithoutCrossingRuntimes() throws {
        let catalog = TimelineSemanticCatalog(assets: (0 ..< 300).map {
            asset(String(format: "%03d", $0), "2027-01-01T12:00:00Z")
        })
        let media = MediaLibraryController()
        let runtime = TimelineSemanticRuntime()
        func makeController(_ runtime: TimelineSemanticRuntime, startsEmpty: Bool = false) throws -> (TimelineSemanticCollectionController, UICollectionView) {
            let controller = TimelineSemanticCollectionController()
            if startsEmpty {
                controller.update(.init(catalog: TimelineSemanticCatalog(assets: []), revision: 0, scale: .square, media: media, namespace: nil,
                                        bottomClearance: 96, topClearance: 64, runtime: runtime, latestRequest: 0, isActive: true,
                                        hiddenThumbnailID: nil, hiddenLivePhotoID: nil, selectAsset: { _, _ in }, selectGroup: { _, _ in },
                                        scaleChanged: { _ in }, scrolled: { _, _, _ in }, visibleAssetsChanged: { _, _, _ in }, refresh: {}))
            }
            controller.update(.init(catalog: catalog, revision: 1, scale: .square, media: media, namespace: nil,
                                    bottomClearance: 96, topClearance: 64, runtime: runtime, latestRequest: 0, isActive: true,
                                    hiddenThumbnailID: nil, hiddenLivePhotoID: nil, selectAsset: { _, _ in }, selectGroup: { _, _ in },
                                    scaleChanged: { _ in }, scrolled: { _, _, _ in }, visibleAssetsChanged: { _, _, _ in }, refresh: {}))
            controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            return try (controller, #require(controller.view.subviews.compactMap { $0 as? UICollectionView }.first))
        }
        let (original, collection) = try makeController(runtime)
        collection.setContentOffset(CGPoint(x: 0, y: collection.contentSize.height * 0.35), animated: false)
        collection.layoutIfNeeded()
        let expectedOffset = collection.contentOffset.y
        original.stop()
        let (restored, restoredCollection) = try makeController(runtime, startsEmpty: true)
        defer { restored.stop() }
        #expect(abs(restoredCollection.contentOffset.y - expectedOffset) < 1)
        let (other, otherCollection) = try makeController(TimelineSemanticRuntime())
        defer { other.stop() }
        #expect(abs(otherCollection.contentOffset.y - expectedOffset) > 100)
        #expect(abs(otherCollection.contentOffset.y - (otherCollection.contentSize.height - otherCollection.bounds.height + 96)) < 1)
    }

    @Test @MainActor func collectionStagesTargetAndAppliesBottomClearanceOnce() throws {
        let catalog = TimelineSemanticCatalog(assets: (0 ..< 60).map { asset(String(format: "%03d", $0), "2027-01-01T12:00:00Z") })
        let controller = TimelineSemanticCollectionController()
        var committed: [TimelineSemanticScale] = []
        var reportedTargets: [MediaPixelSize] = []
        var reportedScales: [TimelineSemanticScale] = []
        var focusedAssets: [String] = []
        let input = TimelineSemanticCollectionView(
            catalog: catalog, revision: 1, scale: .natural, media: MediaLibraryController(), namespace: nil,
            bottomClearance: 96, runtime: TimelineSemanticRuntime(), latestRequest: 0, isActive: true,
            hiddenThumbnailID: nil, hiddenLivePhotoID: nil, selectAsset: { _, _ in }, selectGroup: { _, _ in },
            scaleChanged: { committed.append($0) }, scrolled: { _, _, _ in },
            visibleAssetsChanged: { _, pixels, scale in
                reportedTargets.append(pixels)
                reportedScales.append(scale)
            }, refresh: {},
            focusChanged: { focusedAssets.append($0.id) }
        )
        controller.update(input)
        controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        let collection = try #require(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        #expect(collection.contentInset.bottom == 96)
        #expect(!focusedAssets.isEmpty)
        let assetPath = try #require(collection.indexPathsForVisibleItems.first {
            (collection.dataSource as? UICollectionViewDiffableDataSource<Int, String>)?.itemIdentifier(for: $0)?.hasPrefix("header:") == false
        })
        let assetCell = try #require(collection.cellForItem(at: assetPath))
        let pixels = Int((max(assetCell.bounds.width, assetCell.bounds.height) * controller.traitCollection.displayScale).rounded(.up))
        #expect(reportedTargets.last == MediaPixelSize(width: pixels, height: pixels))
        let attributes = try #require(collection.collectionViewLayout.layoutAttributesForItem(at: assetPath))
        #expect(assetCell.preferredLayoutAttributesFitting(attributes).frame == attributes.frame)
        controller.collectionView(collection, didEndDisplaying: assetCell, forItemAt: assetPath)
        #expect((assetCell as? TimelineSemanticCollectionCell)?.hasContent == false)
        controller.collectionView(collection, willDisplay: assetCell, forItemAt: assetPath)
        #expect((assetCell as? TimelineSemanticCollectionCell)?.hasContent == true)
        #expect(abs(collection.contentSize.height - collection.contentOffset.y - collection.bounds.height + 96) < 0.5)
        controller.changeScale(coarser: true)
        #expect(committed == [.day])
        // The staged destination must not publish a viewport and start thumbnail
        // work while its image is still moving or crossfading into the collection.
        #expect(reportedScales.last == .natural)
        #expect(collection.numberOfItems(inSection: 0) == 1)
        let card = try #require(collection.collectionViewLayout.layoutAttributesForItem(at: IndexPath(item: 0, section: 0)))
        let clearance = collection.bounds.height - 96 - card.frame.maxY
        #expect(clearance >= 12 && clearance <= 24)
        // Rotation interrupts an in-flight settle without a hidden destination
        // or a dependency on the shell's retired scroll-settlement callback.
        controller.view.frame = CGRect(x: 0, y: 0, width: 874, height: 402)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        #expect(committed == [.day])
        #expect(reportedScales.last == .day)
        controller.stop()
        #expect(collection.alpha == 1)
        #expect(controller.view.subviews.count == 1)
    }

    @Test(arguments: [TimelineSemanticScale.square, .natural])
    @MainActor func openingSourceRetainsVisiblePixelsWithoutAViewerCacheAndRejectsReusedCells(scale: TimelineSemanticScale) throws {
        let catalog = TimelineSemanticCatalog(assets: (0 ..< 60).map { asset(String(format: "%03d", $0), "2027-01-01T12:00:00Z") })
        let runtime = TimelineSemanticRuntime()
        let controller = TimelineSemanticCollectionController()
        runtime.controller = controller
        let input = TimelineSemanticCollectionView(
            catalog: catalog, revision: 1, scale: scale, media: MediaLibraryController(), namespace: nil,
            bottomClearance: 96, topClearance: 180, runtime: runtime, latestRequest: 0, isActive: true,
            hiddenThumbnailID: nil, hiddenLivePhotoID: nil, selectAsset: { _, _ in }, selectGroup: { _, _ in },
            scaleChanged: { _ in }, scrolled: { _, _, _ in }, visibleAssetsChanged: { _, _, _ in }, refresh: {}
        )
        controller.update(input)
        defer { controller.stop() }
        controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        let collection = try #require(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        let cell = try #require(collection.visibleCells.compactMap { $0 as? TimelineSemanticCollectionCell }.first { $0.coverAssetID != nil })
        let selected = try #require(catalog.assets.first { $0.id == cell.coverAssetID })
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 60)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 60))
        }
        cell.coverImage = image
        cell.coverImageAssetID = selected.id
        let source = try #require(runtime.openingSource(for: selected))
        #expect(source.image === image)
        #expect(source.target.fillsFrame)
        #expect(source.target.cornerRadius == 0)
        #expect(abs(source.target.imageFrame.width - source.target.imageFrame.height) < 0.001)
        #expect(source.target.imageFrame == controller.dismissalTarget(assetID: selected.id, aspectRatio: selected.aspectRatio)?.imageFrame)

        // The captured source survives cell reuse; lookup cannot return the replacement's pixels.
        cell.coverImage = nil
        cell.coverImageAssetID = nil
        #expect(source.image === image)
        let unloaded = try #require(runtime.openingSource(for: selected))
        #expect(unloaded.image == nil)
        #expect(unloaded.target.imageFrame == source.target.imageFrame)
        cell.coverImage = image
        cell.coverImageAssetID = "another-asset"
        #expect(runtime.openingSource(for: selected)?.image == nil)
        cell.isHidden = true
        #expect(runtime.openingSource(for: selected) == nil)
        cell.isHidden = false
        cell.nodeID = "reused-cell"
        #expect(runtime.openingSource(for: selected) == nil)
    }

    #if DEBUG
        @Test(arguments: [TimelineSemanticScale.square, .natural], [false, true])
        @MainActor func viewerVisibilityRefreshesOnlyItsTargetHostedRoot(scale: TimelineSemanticScale, additional: Bool) throws {
            let catalog = TimelineSemanticCatalog(assets: (0 ..< 60).map { asset("\($0)", "2027-01-01T12:00:00Z") })
            let media = MediaLibraryController(), runtime = TimelineSemanticRuntime()
            let controller = TimelineSemanticCollectionController()
            defer { controller.stop() }
            func input(active: Bool, hidden: String? = nil) -> TimelineSemanticCollectionView {
                let hiddenIDs = Set([hidden].compactMap(\.self))
                return .init(catalog: catalog, revision: 1, scale: scale, media: media, namespace: nil,
                             bottomClearance: 96, topClearance: 90, runtime: runtime, latestRequest: 0, isActive: active,
                             hiddenThumbnailID: additional ? nil : hidden, hiddenLivePhotoID: additional ? nil : hidden,
                             additionalHiddenThumbnailIDs: additional ? hiddenIDs : [], additionalHiddenBadgeIDs: additional ? hiddenIDs : [],
                             selectAsset: { _, _ in }, selectGroup: { _, _ in }, scaleChanged: { _ in },
                             scrolled: { _, _, _ in }, visibleAssetsChanged: { _, _, _ in }, refresh: {})
            }
            controller.update(input(active: true))
            controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
            controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
            let collection = try #require(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
            let photos = collection.visibleCells.compactMap { $0 as? TimelineSemanticCollectionCell }.filter { $0.coverAssetID != nil }
            try #require(photos.count > 1)
            let targetID = try #require(photos.first?.nodeID)
            let before = photos.map { ($0, $0.hostedRootUpdateCount) }
            controller.update(input(active: false, hidden: targetID))
            #expect(!collection.isUserInteractionEnabled && collection.accessibilityElementsHidden)
            for (cell, count) in before {
                #expect(cell.hostedRootUpdateCount == count + (cell.nodeID == targetID ? 1 : 0))
            }
            controller.update(input(active: true))
            #expect(collection.isUserInteractionEnabled && !collection.accessibilityElementsHidden)
            for (cell, count) in before {
                #expect(cell.hostedRootUpdateCount == count + (cell.nodeID == targetID ? 2 : 0))
            }
            controller.update(input(active: false))
            for (cell, count) in before {
                #expect(cell.hostedRootUpdateCount == count + (cell.nodeID == targetID ? 2 : 0))
            }
        }

        @Test @MainActor func inactiveGroupedCoversStillReceiveOneVisibilityRefresh() throws {
            let catalog = TimelineSemanticCatalog(assets: (0 ..< 60).map {
                asset("\($0)", String(format: "2027-01-%02dT12:00:00Z", $0 / 10 + 1))
            })
            let media = MediaLibraryController(), runtime = TimelineSemanticRuntime()
            let controller = TimelineSemanticCollectionController()
            defer { controller.stop() }
            func input(active: Bool) -> TimelineSemanticCollectionView {
                .init(catalog: catalog, revision: 1, scale: .day, media: media, namespace: nil,
                      bottomClearance: 96, topClearance: 90, runtime: runtime, latestRequest: 0, isActive: active,
                      hiddenThumbnailID: nil, hiddenLivePhotoID: nil, selectAsset: { _, _ in }, selectGroup: { _, _ in },
                      scaleChanged: { _ in }, scrolled: { _, _, _ in }, visibleAssetsChanged: { _, _, _ in }, refresh: {})
            }
            controller.update(input(active: true))
            controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
            controller.view.setNeedsLayout(); controller.view.layoutIfNeeded()
            let collection = try #require(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
            let covers = collection.visibleCells.compactMap { $0 as? TimelineSemanticCollectionCell }.filter { $0.coverVisibility != nil }
            try #require(!covers.isEmpty)
            let before = covers.map { ($0, $0.hostedRootUpdateCount) }
            #expect(covers.allSatisfy { $0.coverVisibility?.isVisible == true })
            controller.update(input(active: false))
            for (cell, count) in before {
                #expect(cell.hostedRootUpdateCount == count + 1)
                #expect(cell.coverVisibility?.isVisible == false)
            }
        }
    #endif

    @Test @MainActor func timelineInsetsAlignContentAndScrollIndicatorAtBothEdges() throws {
        let catalog = TimelineSemanticCatalog(assets: (0 ..< 60).map { asset(String(format: "%03d", $0), "2027-01-01T12:00:00Z") })
        let controller = TimelineSemanticCollectionController()
        var input = TimelineSemanticCollectionView(
            catalog: catalog, revision: 1, scale: .natural, media: MediaLibraryController(), namespace: nil,
            bottomClearance: 96, topClearance: 180, runtime: TimelineSemanticRuntime(), latestRequest: 0, isActive: true,
            hiddenThumbnailID: nil, hiddenLivePhotoID: nil, selectAsset: { _, _ in }, selectGroup: { _, _ in },
            scaleChanged: { _ in }, scrolled: { _, _, _ in }, visibleAssetsChanged: { _, _, _ in }, refresh: {}
        )
        controller.update(input)
        controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        let collection = try #require(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        #expect(!collection.automaticallyAdjustsScrollIndicatorInsets)
        #expect(collection.contentInset.top == 180)
        #expect(collection.contentInset.bottom == 96)
        #expect(collection.verticalScrollIndicatorInsets.top == 180 + TimelineSemanticProjection.topPadding)
        #expect(collection.verticalScrollIndicatorInsets.bottom == 96 + TimelineSemanticProjection.bottomPadding)

        let last = try #require(collection.collectionViewLayout.layoutAttributesForItem(
            at: IndexPath(item: collection.numberOfItems(inSection: 0) - 1, section: 0)
        ))
        #expect(abs(last.frame.maxY - collection.contentOffset.y
                - (collection.bounds.height - collection.verticalScrollIndicatorInsets.bottom)) < 0.5)

        collection.contentOffset.y = -180
        let first = try #require(collection.collectionViewLayout.layoutAttributesForItem(at: IndexPath(item: 0, section: 0)))
        #expect(abs(first.frame.minY - collection.contentOffset.y - collection.verticalScrollIndicatorInsets.top) < 0.5)

        input.topClearance = 120
        let installCount = controller.installationCount
        controller.update(input)
        #expect(collection.contentOffset.y == -120)
        #expect(controller.installationCount == installCount)
        controller.stop()
    }

    @Test @MainActor func nativeWindowGrowthPreservesVisibleFramesAndCells() async throws {
        let catalog = TimelineSemanticCatalog(assets: (0 ..< 900).map { asset(String(format: "%04d", $0), "2027-01-01T12:00:00Z") })
        let controller = TimelineSemanticCollectionController()
        defer { controller.stop() }
        controller.update(TimelineSemanticCollectionView(
            catalog: catalog, revision: 1, scale: .natural, media: MediaLibraryController(), namespace: nil,
            bottomClearance: 96, runtime: TimelineSemanticRuntime(), latestRequest: 0, isActive: true,
            hiddenThumbnailID: nil, hiddenLivePhotoID: nil, selectAsset: { _, _ in }, selectGroup: { _, _ in },
            scaleChanged: { _ in }, scrolled: { _, _, _ in }, visibleAssetsChanged: { _, _, _ in }, refresh: {}
        ))
        controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        let collection = try #require(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        let dataSource = try #require(collection.dataSource as? UICollectionViewDiffableDataSource<Int, String>)
        collection.delegate = nil
        // The window now retains its position in the full timeline. Exercise
        // growth near its oldest cells rather than assuming a local Y origin.
        let firstAssetPath = try #require((0 ..< collection.numberOfItems(inSection: 0)).map {
            IndexPath(item: $0, section: 0)
        }.first { dataSource.itemIdentifier(for: $0)?.hasPrefix("header:") == false })
        let firstAsset = try #require(collection.collectionViewLayout.layoutAttributesForItem(at: firstAssetPath))
        collection.contentOffset.y = firstAsset.frame.minY + 300
        collection.layoutIfNeeded()
        let before = Dictionary(uniqueKeysWithValues: collection.indexPathsForVisibleItems.compactMap { path -> (String, (CGRect, UICollectionViewCell))? in
            guard let id = dataSource.itemIdentifier(for: path), !id.hasPrefix("header:"),
                  let cell = collection.cellForItem(at: path) else { return nil }
            return (id, (cell.frame.offsetBy(dx: 0, dy: -collection.contentOffset.y), cell))
        })
        #expect(!before.isEmpty)
        let initialCount = collection.numberOfItems(inSection: 0)
        collection.delegate = controller
        controller.scrollViewDidScroll(collection)
        // The queued main-actor expansion yields before installing its window.
        // Await that operation, rather than assuming a 10 ms scheduling budget.
        let expansion = try #require(controller.windowExpansionTask)
        await expansion.value
        collection.layoutIfNeeded()
        var compared = 0
        for path in collection.indexPathsForVisibleItems {
            guard let id = dataSource.itemIdentifier(for: path), let old = before[id],
                  let cell = collection.cellForItem(at: path) else { continue }
            let frame = cell.frame.offsetBy(dx: 0, dy: -collection.contentOffset.y)
            compared += 1
            #expect(abs(frame.minY - old.0.minY) < 0.5)
            #expect(frame.minX == old.0.minX)
            #expect(cell === old.1)
        }
        #expect(compared == before.count)
        let expandedCount = collection.numberOfItems(inSection: 0)
        #expect(expandedCount > initialCount)
        controller.scrollViewDidScroll(collection)
        let recheck = try #require(controller.windowExpansionTask)
        await recheck.value
        #expect(collection.numberOfItems(inSection: 0) == expandedCount)
    }

    @Test @MainActor func latestJumpWithCatalogRefreshInstallsOnlyFinalWindow() throws {
        let media = MediaLibraryController()
        let controller = TimelineSemanticCollectionController()
        func input(count: Int, revision: UInt64, latestRequest: Int) -> TimelineSemanticCollectionView {
            TimelineSemanticCollectionView(
                catalog: TimelineSemanticCatalog(assets: (0 ..< count).map {
                    asset(String(format: "%03d", $0), "2027-01-01T12:00:00Z")
                }),
                revision: revision, scale: .natural, media: media, namespace: nil,
                bottomClearance: 96, runtime: TimelineSemanticRuntime(), latestRequest: latestRequest, isActive: true,
                hiddenThumbnailID: nil, hiddenLivePhotoID: nil, selectAsset: { _, _ in }, selectGroup: { _, _ in },
                scaleChanged: { _ in }, scrolled: { _, _, _ in }, visibleAssetsChanged: { _, _, _ in }, refresh: {}
            )
        }
        controller.update(input(count: 60, revision: 1, latestRequest: 0))
        controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        let before = controller.installationCount

        controller.update(input(count: 90, revision: 2, latestRequest: 1))

        let collection = try #require(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        #expect(controller.installationCount == before + 1)
        let remaining = collection.contentSize.height - collection.contentOffset.y - collection.bounds.height + 96
        #expect(remaining >= -0.5 && remaining <= collection.bounds.height + 0.5)
        controller.stop()
    }

    @Test func latestScrollSettlesWithinOneMaterializedViewport() {
        #expect(TimelineLatestScrollPolicy.startOffset(distance: 9900, destination: 10000, minimumOffset: -64, viewportHeight: 800, reduceMotion: false) == 9200)
        #expect(TimelineLatestScrollPolicy.startOffset(distance: 100, destination: 10000, minimumOffset: -64, viewportHeight: 800, reduceMotion: false) == 9900)
        #expect(TimelineLatestScrollPolicy.startOffset(distance: 0, destination: 10000, minimumOffset: -64, viewportHeight: 800, reduceMotion: false) == 10000)
        #expect(TimelineLatestScrollPolicy.startOffset(distance: 9900, destination: 10000, minimumOffset: -64, viewportHeight: 800, reduceMotion: true) == 10000)
        #expect(TimelineLatestScrollPolicy.startOffset(distance: 9900, destination: 100, minimumOffset: -64, viewportHeight: 800, reduceMotion: false) == -64)
    }

    @Test func latestScrollSpringRetainsVelocityAndIsRefreshRateIndependent() {
        var singleStep = TimelineLatestScrollSpring(position: 0, velocity: 900, destination: 1000)
        var splitStep = singleStep
        _ = singleStep.advance(by: 1.0 / 60)
        _ = splitStep.advance(by: 1.0 / 120)
        _ = splitStep.advance(by: 1.0 / 120)
        #expect(abs(singleStep.position - splitStep.position) < 0.0001)
        #expect(abs(singleStep.velocity - splitStep.velocity) < 0.0001)
        let position = singleStep.position
        let velocity = singleStep.velocity
        singleStep.destination = 1400
        #expect(singleStep.position == position && singleStep.velocity == velocity)
        for _ in 0 ..< 120 {
            _ = singleStep.advance(by: 1.0 / 120)
        }
        #expect(singleStep.position == 1400 && singleStep.velocity == 0)
    }

    @Test @MainActor func returningFromYearsRetiresCoverObserversWithoutPublishing() throws {
        let media = MediaLibraryController()
        let controller = TimelineSemanticCollectionController()
        let catalog = TimelineSemanticCatalog(assets: (2010 ... 2026).map {
            asset(String($0), "\($0)-01-01T12:00:00Z")
        })
        func input(scale: TimelineSemanticScale, latestRequest: Int) -> TimelineSemanticCollectionView {
            TimelineSemanticCollectionView(
                catalog: catalog, revision: 1, scale: scale, media: media, namespace: nil,
                bottomClearance: 96, runtime: TimelineSemanticRuntime(), latestRequest: latestRequest, isActive: true,
                hiddenThumbnailID: nil, hiddenLivePhotoID: nil, selectAsset: { _, _ in }, selectGroup: { _, _ in },
                scaleChanged: { _ in }, scrolled: { _, _, _ in }, visibleAssetsChanged: { _, _, _ in }, refresh: {}
            )
        }
        controller.update(input(scale: .year, latestRequest: 0))
        controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        let collection = try #require(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        let outgoing = collection.visibleCells.compactMap { ($0 as? TimelineSemanticCollectionCell)?.coverVisibility }
        #expect(!outgoing.isEmpty)
        var publications = 0
        var subscriptions = outgoing.map { visibility in
            visibility.objectWillChange.sink { publications += 1 }
        }

        // This is the synchronous install used by the Photos tab's latest jump.
        controller.update(input(scale: .natural, latestRequest: 1))
        #expect(publications == 0)
        #expect(collection.visibleCells.allSatisfy { ($0 as? TimelineSemanticCollectionCell)?.coverVisibility == nil })

        controller.update(input(scale: .year, latestRequest: 1))
        let incoming = collection.visibleCells.compactMap { ($0 as? TimelineSemanticCollectionCell)?.coverVisibility }
        #expect(!incoming.isEmpty)
        #expect(incoming.allSatisfy { current in !outgoing.contains { $0 === current } })
        for visibility in incoming {
            #expect(visibility.isVisible)
        }
        subscriptions += incoming.map { visibility in
            visibility.objectWillChange.sink { publications += 1 }
        }
        controller.stop()
        #expect(publications == 0)
        withExtendedLifetime(subscriptions) {}
    }

    @Test @MainActor func toolbarBackDispatchesHoldOnRecognitionAndTapOnCompletion() {
        var backs = 0
        var rootReturns = 0
        let coordinator = TimelineBackGestureSurface.Coordinator(back: { backs += 1 }, returnToTimeline: { rootReturns += 1 })
        let recognizer = SemanticTestPinch()
        recognizer.testState = .began
        coordinator.tapped(recognizer)
        coordinator.held(recognizer)
        #expect(backs == 0 && rootReturns == 1)
        recognizer.testState = .changed
        coordinator.held(recognizer)
        recognizer.testState = .ended
        coordinator.held(recognizer)
        #expect(rootReturns == 1)
        coordinator.tapped(recognizer)
        #expect(backs == 1)
        recognizer.testState = .cancelled
        coordinator.held(recognizer)
        coordinator.tapped(recognizer)
        #expect(backs == 1 && rootReturns == 1)
    }

    @Test @MainActor func coverVisibilityDefersRepresentableUpdatesAndRejectsSupersededChanges() async {
        let visibility = TimelineSemanticCoverVisibility(isVisible: false)
        var publications = 0
        let subscription = visibility.objectWillChange.sink { publications += 1 }
        visibility.setVisible(true, deferred: true)
        #expect(!visibility.isVisible && publications == 0)
        visibility.setVisible(false, deferred: true)
        await Task.yield()
        #expect(!visibility.isVisible && publications == 0)
        visibility.setVisible(true, deferred: true)
        for _ in 0 ..< 100 where !visibility.isVisible {
            await Task.yield()
        }
        #expect(visibility.isVisible && publications == 1)
        withExtendedLifetime(subscription) {}
    }

    @Test @MainActor func coverVisibilityPublishesOnlyLiveVisibilityChanges() {
        let visibility = TimelineSemanticCoverVisibility(isVisible: false)
        var publications = 0
        let subscription = visibility.objectWillChange.sink { publications += 1 }
        visibility.setVisible(false)
        #expect(publications == 0)
        visibility.setVisible(true)
        #expect(visibility.isVisible)
        #expect(publications == 1)
        visibility.setVisible(true)
        #expect(publications == 1)
        withExtendedLifetime(subscription) {}
    }

    private func date(_ value: String) -> Date {
        try! Date(value, strategy: .iso8601)
    }

    @Test @MainActor func zoomCoversEveryIncomingViewportTileWithoutVisibleSourceMembership() throws {
        let start = date("2026-01-01T12:00:00Z")
        let assets = (0 ..< 180).map { i in
            let base = asset("day-\(i)", "2026-01-01T12:00:00Z")
            return TimelineAssetSummary(id: base.id, ownerID: base.ownerID,
                                        capturedAt: start.addingTimeInterval(Double(i) * 86400), uploadedAt: start,
                                        localOffsetHours: 0, mediaKind: .image, durationMilliseconds: nil, aspectRatio: 1,
                                        isFavorite: false, visibility: .timeline, livePhotoVideoID: nil, stack: nil,
                                        projectionType: nil, thumbhash: nil, thumbnailRevision: start)
        }
        let controller = TimelineSemanticCollectionController()
        controller.update(TimelineSemanticCollectionView(
            catalog: TimelineSemanticCatalog(assets: assets), revision: 1, scale: .day, media: MediaLibraryController(), namespace: nil,
            bottomClearance: 96, runtime: TimelineSemanticRuntime(), latestRequest: 0, isActive: true,
            hiddenThumbnailID: nil, hiddenLivePhotoID: nil, selectAsset: { _, _ in }, selectGroup: { _, _ in },
            scaleChanged: { _ in }, scrolled: { _, _, _ in }, visibleAssetsChanged: { _, _, _ in }, refresh: {}
        ))
        controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        controller.changeScale(coarser: true)
        let collection = try #require(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        let dataSource = try #require(collection.dataSource as? UICollectionViewDiffableDataSource<Int, String>)
        let visibleIDs = Set(collection.indexPathsForVisibleItems.compactMap { dataSource.itemIdentifier(for: $0) })
        let surface = try #require(controller.view.subviews.first { $0 !== collection })
        let mediaSurface = try #require(surface.subviews.first { $0.accessibilityIdentifier == "semantic-zoom-media" })
        let covered = Set(mediaSurface.subviews.compactMap { view -> String? in
            guard let id = view.accessibilityIdentifier, id.hasPrefix("semantic-zoom-target:") else { return nil }
            return String(id.dropFirst("semantic-zoom-target:".count))
        })
        #expect(visibleIDs.count > 1)
        #expect(visibleIDs.isSubset(of: covered))
        controller.stop()
    }

    @Test @MainActor func coldGroupLogoStaysSquareAndHandsOffWithoutBecomingAnAssetImage() throws {
        let tile = TimelineSemanticTransitionImageView(image: nil)
        let logo = tile.placeholderView.logoView
        tile.frame = CGRect(x: 0, y: 0, width: 240, height: 100)
        tile.setNeedsLayout()
        tile.layoutIfNeeded()
        #expect(tile.image == nil)
        #expect(!logo.isHidden)
        #expect(logo.frame == CGRect(x: 95, y: 25, width: 50, height: 50))

        tile.frame.size = CGSize(width: 100, height: 240)
        tile.setNeedsLayout()
        tile.layoutIfNeeded()
        #expect(logo.frame == CGRect(x: 25, y: 95, width: 50, height: 50))
        #expect(logo.transform == .identity)

        let compact = RemmichCoverPlaceholder.Caption(title: "November", count: 42, isFeatured: false)
        let featured = RemmichCoverPlaceholder.Caption(title: "A long date title that wraps onto a second line", count: 42, isFeatured: true)
        tile.placeholderView.sourceCaption = compact
        tile.placeholderView.caption = featured
        tile.placeholderView.progress = 0
        tile.setNeedsLayout()
        tile.layoutIfNeeded()
        let start = logo.frame
        #expect(start.midY < tile.bounds.midY)
        tile.placeholderView.progress = 1
        tile.setNeedsLayout()
        tile.layoutIfNeeded()
        let end = logo.frame
        #expect(end.midY < start.midY)
        #expect(end.width == end.height)
        tile.placeholderView.progress = 0.5
        tile.setNeedsLayout()
        tile.layoutIfNeeded()
        #expect(abs(logo.frame.midY - (start.midY + end.midY) / 2) < 0.01)

        tile.hidePlaceholderForHandoff()
        #expect(tile.placeholderView.isHidden)
        #expect(tile.image == nil)
        let image = try #require(UIImage(systemName: "circle.fill"))
        tile.image = image
        #expect(tile.image === image)
        #expect(tile.placeholderView.isHidden)
    }

    @Test @MainActor func logoCenterExcludesWrappedAndScaledCaptions() {
        let size = CGSize(width: 200, height: 240)
        let traits = UITraitCollection(preferredContentSizeCategory: .large)
        let short = RemmichCoverPlaceholder.Caption(title: "November", count: 42, isFeatured: true)
        let wrapped = RemmichCoverPlaceholder.Caption(title: "A long date title that wraps onto a second line", count: 42, isFeatured: true)
        let shortFrame = RemmichCoverPlaceholder.frame(in: size, caption: short, traits: traits)
        let wrappedFrame = RemmichCoverPlaceholder.frame(in: size, caption: wrapped, traits: traits)
        #expect(shortFrame.midX == size.width / 2)
        #expect(shortFrame.midY < size.height / 2)
        #expect(wrappedFrame.midY < shortFrame.midY)
        let scaledFrame = RemmichCoverPlaceholder.frame(
            in: size, caption: wrapped, traits: UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)
        )
        #expect(scaledFrame.midY < wrappedFrame.midY)
        let tinyFrame = RemmichCoverPlaceholder.frame(in: CGSize(width: 200, height: 8), caption: short, traits: traits)
        #expect(tinyFrame.size == .zero)
        #expect(tinyFrame.midY == 0)
    }

    @Test @MainActor func groupedCoverCompletionFillsEmptyTransitionAndRejectsStaleOrLateImages() throws {
        let start = date("2026-01-01T12:00:00Z")
        let assets = (0 ..< 90).map { index in
            TimelineAssetSummary(id: "day-\(index)", ownerID: "owner",
                                 capturedAt: start.addingTimeInterval(Double(index) * 86400), uploadedAt: start,
                                 localOffsetHours: 0, mediaKind: .image, durationMilliseconds: nil, aspectRatio: 1,
                                 isFavorite: false, visibility: .timeline, livePhotoVideoID: nil, stack: nil,
                                 projectionType: nil, thumbhash: nil, thumbnailRevision: start)
        }
        let controller = TimelineSemanticCollectionController()
        controller.update(TimelineSemanticCollectionView(
            catalog: TimelineSemanticCatalog(assets: assets), revision: 1, scale: .natural,
            media: MediaLibraryController(), namespace: nil, bottomClearance: 96,
            runtime: TimelineSemanticRuntime(), latestRequest: 0, isActive: true,
            hiddenThumbnailID: nil, hiddenLivePhotoID: nil, selectAsset: { _, _ in }, selectGroup: { _, _ in },
            scaleChanged: { _ in }, scrolled: { _, _, _ in }, visibleAssetsChanged: { _, _, _ in }, refresh: {}
        ))
        controller.view.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        controller.changeScale(coarser: true)
        let collection = try #require(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        let surface = try #require(controller.view.subviews.last)
        let mediaSurface = try #require(surface.subviews.first { $0.accessibilityIdentifier == "semantic-zoom-media" })
        let tiles = mediaSurface.subviews.compactMap { $0 as? UIImageView }
        let cell = try #require(collection.visibleCells.compactMap { $0 as? TimelineSemanticCollectionCell }.first { cell in
            guard let nodeID = cell.nodeID else { return false }
            return tiles.contains { $0.accessibilityIdentifier == "semantic-zoom-target:\(nodeID)" && $0.image == nil }
        })
        let nodeID = try #require(cell.nodeID)
        let assetID = try #require(cell.coverAssetID)
        let tile = try #require(tiles.first { $0.accessibilityIdentifier == "semantic-zoom-target:\(nodeID)" })
        let logo = try #require((tile as? TimelineSemanticTransitionImageView)?.placeholderView)
        #expect(!logo.isHidden)
        let image = try #require(UIImage(systemName: "circle.fill"))
        let otherImage = try #require(UIImage(systemName: "square.fill"))
        let otherAsset = try #require(assets.first { $0.id != assetID })

        controller.groupCoverDidLoad(image, assetID: otherAsset.id, thumbnailRevision: start, nodeID: nodeID, cell: cell)
        controller.groupCoverDidLoad(image, assetID: assetID, thumbnailRevision: start.addingTimeInterval(1), nodeID: nodeID, cell: cell)
        controller.groupCoverDidLoad(image, assetID: assetID, thumbnailRevision: start, nodeID: "old-\(nodeID)", cell: cell)
        #expect(tile.image == nil)
        #expect(!logo.isHidden)
        controller.groupCoverDidLoad(image, assetID: assetID, thumbnailRevision: start, nodeID: nodeID, cell: cell)
        #expect(tile.image === image)
        #expect(logo.isHidden)
        #expect(cell.coverImageAssetID == assetID)
        // An existing local/transition image retains ownership on a second completion.
        controller.groupCoverDidLoad(otherImage, assetID: assetID, thumbnailRevision: start, nodeID: nodeID, cell: cell)
        #expect(tile.image === image)
        controller.stop()
        tile.image = nil
        controller.groupCoverDidLoad(image, assetID: assetID, thumbnailRevision: start, nodeID: nodeID, cell: cell)
        #expect(tile.image == nil)
    }

    @Test @MainActor func historyLoadingFillsGapsBeforeAnOlderLoadedIsland() async {
        let buckets = (1 ... 7).reversed().map { TimelineBucketSummary(id: .init(rawValue: String(format: "2027-%02d-01", $0)), assetCount: 1) }
        let reader = SemanticHistoryReader(buckets: buckets, emptyIDs: [])
        let store = PhotosTimelineStore(reader: reader)
        await store.load()
        await store.loadBucket(buckets[1].id)
        await store.loadBucket(buckets[4].id)
        #expect(store.sectionsByID[buckets[2].id]?.assets.isEmpty == true)
        await store.loadOlderSemanticPage()
        #expect(store.sectionsByID[buckets[2].id]?.loadState == .loaded)
        #expect(store.sectionsByID[buckets[2].id]?.assets.isEmpty == false)
    }

    @Test @MainActor func emptyNewestPeriodsAdvanceToDisplayableHistory() async {
        let buckets = ["2027-03-01", "2027-02-01", "2027-01-01"].map { TimelineBucketSummary(id: .init(rawValue: $0), assetCount: 1) }
        let reader = SemanticHistoryReader(buckets: buckets, emptyIDs: Set(buckets.prefix(2).map(\.id)))
        let store = PhotosTimelineStore(reader: reader)
        await store.load()
        await store.loadOlderSemanticPage()
        #expect(store.semanticAssetsSnapshot().count == 1)
        #expect(store.sectionsByID[buckets[2].id]?.loadState == .loaded)
        #expect(!store.hasUnloadedSemanticBuckets)
    }

    @Test @MainActor func entirelyFilteredHistoryFinishesWithAnExplicitEmptyState() async {
        let buckets = ["2027-03-01", "2027-02-01", "2027-01-01"].map { TimelineBucketSummary(id: .init(rawValue: $0), assetCount: 1) }
        let reader = SemanticHistoryReader(buckets: buckets, emptyIDs: Set(buckets.map(\.id)))
        let store = PhotosTimelineStore(reader: reader)
        await store.load()
        await store.loadOlderSemanticPage()
        #expect(store.semanticAssetsSnapshot().isEmpty)
        #expect(store.semanticHistoryState == .empty)
        #expect(!store.hasUnloadedSemanticBuckets)
    }

    @Test func semanticWeeksMatchTheExistingCrossMonthCatalog() throws {
        let december = TimelineBucketSummary(id: .init(rawValue: "2026-12-01"), assetCount: 1)
        let january = TimelineBucketSummary(id: .init(rawValue: "2027-01-01"), assetCount: 2)
        let decAssets = [asset("dec-31", "2026-12-31T12:00:00Z")]
        let janAssets = [asset("jan-4", "2027-01-04T12:00:00Z"), asset("jan-1", "2027-01-01T12:00:00Z")]
        let old = TimelineRangeCatalog.libraryWeeks(endingIn: january.id,
                                                    current: .init(summary: january, assets: janAssets, loadState: .loaded, contentRevision: 1),
                                                    previous: .init(summary: december, assets: decAssets, loadState: .loaded, contentRevision: 1), hasNextMonth: false)
        let semantic = TimelineSemanticCatalog(assets: decAssets + janAssets)
        let groups = try #require(semantic.groups[.week])
        #expect(groups.map(\.assets.count) == old.map(\.assetCount))
        #expect(groups.map(\.id) == old.map { "week:\($0.id.id)" })
    }

    private func asset(_ id: String, _ timestamp: String) -> TimelineAssetSummary {
        TimelineAssetSummary(id: id, ownerID: "owner", capturedAt: date(timestamp), uploadedAt: date(timestamp),
                             localOffsetHours: 0, mediaKind: .image, durationMilliseconds: nil, aspectRatio: 1.5,
                             isFavorite: false, visibility: .timeline, livePhotoVideoID: nil, stack: nil,
                             projectionType: nil, thumbhash: nil, thumbnailRevision: date(timestamp))
    }
}

@MainActor
private final class SemanticTestPinch: UIPinchGestureRecognizer {
    var testState: UIGestureRecognizer.State = .possible
    var point = CGPoint.zero

    override var state: UIGestureRecognizer.State {
        get { testState }
        set { testState = newValue }
    }

    override func location(in _: UIView?) -> CGPoint {
        point
    }
}

private actor SemanticHistoryReader: TimelineReading {
    let buckets: [TimelineBucketSummary]
    let emptyIDs: Set<TimelineBucketID>

    init(buckets: [TimelineBucketSummary], emptyIDs: Set<TimelineBucketID>) {
        self.buckets = buckets
        self.emptyIDs = emptyIDs
    }

    func bucketSummaries(query _: TimelineQuery) async throws -> [TimelineBucketSummary] {
        buckets
    }

    func assets(in bucketID: TimelineBucketID, query _: TimelineQuery) async throws -> [TimelineAssetSummary] {
        if emptyIDs.contains(bucketID) {
            return []
        }
        let date = bucketID.displayDate!
        return [.init(id: bucketID.rawValue, ownerID: "owner", capturedAt: date, uploadedAt: date,
                      localOffsetHours: 0, mediaKind: .image, durationMilliseconds: nil, aspectRatio: 1,
                      isFavorite: false, visibility: .timeline, livePhotoVideoID: nil, stack: nil,
                      projectionType: nil, thumbhash: nil, thumbnailRevision: date)]
    }

    func memories() async throws -> [TimelineMemorySummary] {
        []
    }
}
