#if DEBUG
    import Foundation
    import Nuke

    nonisolated enum MediaDiskCacheSelfcheck {
        @concurrent static func run() async throws -> [String: Bool] {
            let root = URL.temporaryDirectory.appendingPathComponent("media-cache-check-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let legacy = try DataCache(path: root.appendingPathComponent("legacy"))
            legacy.sizeLimit = 4096
            let protected = try DataCache(path: root.appendingPathComponent("thumbnails"))
            protected.sizeLimit = 64 * 1024
            let cache = MediaDiskCache(general: legacy, serverThumbnails: protected)
            let key = "server-edited-v1|remmich-v1|fixture|owner|asset|thumbnail|version1|256x256"
            let photo = "device-thumbnail-v1|" + key
            let original = "remmich-v1|fixture|owner|asset|original|version1|source"
            let bytes = Data(repeating: 17, count: 3000)
            // Reproduce the old shared-cache loss with a real Nuke eviction.
            legacy.storeData(bytes, for: key)
            legacy.storeData(Data(repeating: 42, count: 64 * 1024), for: original)
            legacy.flush(); legacy.sweep()
            let oldLost = legacy.cachedData(for: key) == nil
            cache.storeData(bytes, for: key)
            cache.storeData(bytes, for: photo)
            cache.storeData(Data(repeating: 42, count: 64 * 1024), for: original)
            cache.flush(); legacy.sweep()
            let isolated = cache.cachedData(for: key) == bytes && legacy.cachedData(for: photo) == nil
            let cold = try cache.independentAfterFlush()
            let coldRead = cold.cachedData(for: key) == bytes
            let migrationKey = key.replacingOccurrences(of: "asset|", with: "legacy-asset|")
            legacy.storeData(bytes, for: migrationKey); legacy.flush()
            let migrated = cache.cachedData(for: migrationKey) == bytes
            cache.flush(); legacy.sweep()
            let retained = protected.cachedData(for: migrationKey) == bytes && cache.cachedData(for: migrationKey) == bytes
            legacy.storeData(bytes, for: migrationKey)
            cache.removeData(for: migrationKey); cache.flush()
            let removed = cache.cachedData(for: migrationKey) == nil
            let foreign = try MediaDiskCache(general: DataCache(path: root.appendingPathComponent("other-general")),
                                             serverThumbnails: DataCache(path: root.appendingPathComponent("other-thumbnails")))
            let checks = ["sharedCacheReproducesThumbnailEviction": oldLost,
                          "viewerAndPhotosChurnCannotEvictServerThumbnail": isolated,
                          "independentColdCacheRetainsThumbnail": coldRead,
                          "legacyExactRevisionMigratesWithoutNetwork": migrated && retained,
                          "removalCannotResurrectLegacyThumbnail": removed,
                          "newRevisionCannotUseOldPixels": cache.cachedData(for: key.replacingOccurrences(of: "version1", with: "version2")) == nil,
                          "foreignAccountCannotReadThumbnail": foreign.cachedData(for: key) == nil,
                          "onlyServerThumbnailKeysAreProtected": MediaDiskCache.isServerThumbnail(key)
                              && !MediaDiskCache.isServerThumbnail(photo) && !MediaDiskCache.isServerThumbnail(original)
                              && !MediaDiskCache.isServerThumbnail(key.replacingOccurrences(of: "|thumbnail|", with: "|preview|"))]
            cache.removeAll(); cache.flush()
            return checks.merging(["accountCacheRemovalClearsBothPartitions": legacy.cachedData(for: original) == nil && protected.cachedData(for: key) == nil]) { _, new in new }
        }
    }
#endif
