import Foundation
import Observation
import Photos

/// 单张显式收藏；远端先核实所有者，再写入并读回。切换账号/来源后的结果不能回填旧页面。
@MainActor @Observable
final class ViewerFavoriteController {
    private(set) var values: [String: Bool] = [:]
    private(set) var busy = false
    var error: String?
    private var context = UUID()
    private var requests: [String: UUID] = [:]

    func value(for asset: TimelineAssetSummary) -> Bool {
        values[asset.id] ?? asset.isFavorite
    }

    func canChange(_ asset: TimelineAssetSummary, manager: LibraryManagementController, local: SavedPhotosLibrary?) -> Bool {
        if let local {
            return local.canFavorite(timelineID: asset.id)
        }
        return manager.client?.userID == asset.ownerID
    }

    func reset() {
        context = UUID(); requests.removeAll(); values.removeAll(); busy = false; error = nil
    }

    func refresh(_ asset: TimelineAssetSummary, manager: LibraryManagementController, local: SavedPhotosLibrary?) async {
        guard !busy else { return }
        if let local {
            values[asset.id] = local.item(timelineID: asset.id)?.asset.isFavorite ?? asset.isFavorite; return
        }
        guard let client = manager.client else { return }
        let owner = context, generation = manager.generation, request = UUID()
        requests[asset.id] = request
        do {
            let fresh = try await client.asset(asset.id)
            guard !Task.isCancelled, owner == context, generation == manager.generation,
                  requests[asset.id] == request, fresh.id == asset.id, fresh.ownerId == asset.ownerID else { return }
            values[asset.id] = fresh.isFavorite
        } catch { /* 离线保留当前已知状态，不把读取失败伪装成未收藏。 */ }
    }

    func toggle(_ asset: TimelineAssetSummary, manager: LibraryManagementController, local: SavedPhotosLibrary?) async {
        guard !busy, !manager.busy, canChange(asset, manager: manager, local: local) else { return }
        let owner = context, generation = manager.generation, request = UUID()
        let desired = !value(for: asset)
        requests[asset.id] = request; busy = true; error = nil
        defer {
            if owner == context {
                busy = false
            }
        }
        do {
            if let local {
                try await local.setFavorite(timelineID: asset.id, value: desired)
            } else {
                let changed = try await manager.perform(publishChange: false) { client in
                    let fresh = try await client.asset(asset.id)
                    guard fresh.id == asset.id, fresh.ownerId == asset.ownerID, fresh.ownerId == client.userID,
                          !fresh.isTrashed, ["timeline", "archive"].contains(fresh.visibility) else { throw LibraryWriteError.unavailable }
                    if fresh.isFavorite == desired {
                        return false
                    }
                    try Task.checkCancellation()
                    try await client.update(asset.id, favorite: desired)
                    let verified = try await client.asset(asset.id)
                    guard verified.id == asset.id, verified.ownerId == fresh.ownerId, !verified.isTrashed,
                          verified.isFavorite == desired else { throw LibraryWriteError.unavailable }
                    return true
                }
                if changed {
                    manager.publishChanges(ifGeneration: generation)
                }
            }
            guard !Task.isCancelled, owner == context, generation == manager.generation, requests[asset.id] == request else { return }
            values[asset.id] = desired
        } catch {
            guard owner == context, generation == manager.generation, !Task.isCancelled else { return }
            error = "Couldn’t update favorite. Try again."
        }
    }
}
