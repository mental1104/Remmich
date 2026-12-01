import Foundation
import Nuke

/// Keep server thumbnails available when Photos thumbnails or viewer originals
/// churn the ordinary cache. Each account and derivative still has its own exact
/// revision key. This stores disposable preview bytes, never Photos instances.
final nonisolated class MediaDiskCache: DataCaching, Sendable {
    let general: DataCache
    let serverThumbnails: DataCache

    convenience init(scope: MediaAccountScope) throws {
        let general = try DataCache(name: "Remmich.Media.\(scope.cacheNamespace)")
        general.sizeLimit = 512 * 1024 * 1024
        let server = try DataCache(name: "Remmich.ServerThumbnails.\(scope.cacheNamespace)")
        server.sizeLimit = 256 * 1024 * 1024
        self.init(general: general, serverThumbnails: server)
    }

    init(general: DataCache, serverThumbnails: DataCache) {
        self.general = general
        self.serverThumbnails = serverThumbnails
    }

    static func isServerThumbnail(_ key: String) -> Bool {
        key.hasPrefix("server-edited-v1|remmich-v1|") && key.contains("|thumbnail|")
    }

    func cachedData(for key: String) -> Data? {
        guard Self.isServerThumbnail(key) else { return general.cachedData(for: key) }
        if let data = serverThumbnails.cachedData(for: key) {
            return data
        }
        // Preserve old installations. Copy only the requested exact revision;
        // do not scan files, weaken source policy, clear old data, or fetch media.
        guard let legacy = general.cachedData(for: key) else { return nil }
        serverThumbnails.storeData(legacy, for: key)
        return legacy
    }

    func containsData(for key: String) -> Bool {
        Self.isServerThumbnail(key)
            ? serverThumbnails.containsData(for: key) || general.containsData(for: key)
            : general.containsData(for: key)
    }

    func storeData(_ data: Data, for key: String) {
        (Self.isServerThumbnail(key) ? serverThumbnails : general).storeData(data, for: key)
    }

    func removeData(for key: String) {
        general.removeData(for: key)
        if Self.isServerThumbnail(key) {
            serverThumbnails.removeData(for: key)
        }
    }

    func removeAll() {
        general.removeAll()
        serverThumbnails.removeAll()
    }

    func flush() {
        general.flush()
        serverThumbnails.flush()
    }

    /// Debug cold reads must not see either writer's staging buffer.
    func independentAfterFlush() throws -> MediaDiskCache {
        flush()
        let general = try DataCache(path: general.path)
        general.sizeLimit = self.general.sizeLimit
        let thumbnails = try DataCache(path: serverThumbnails.path)
        thumbnails.sizeLimit = serverThumbnails.sizeLimit
        return MediaDiskCache(general: general, serverThumbnails: thumbnails)
    }
}
