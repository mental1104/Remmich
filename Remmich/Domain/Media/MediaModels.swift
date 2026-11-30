import Foundation

nonisolated enum MediaDerivative: String, Codable, Hashable, Sendable {
    case thumbnail
    case preview
    case fullSize
    case original
    case videoPlayback
}

nonisolated struct MediaPixelSize: Codable, Hashable, Sendable {
    let width: Int
    let height: Int

    init(width: Int, height: Int) {
        self.width = max(1, width)
        self.height = max(1, height)
    }
}

nonisolated struct MediaRequestDescriptor: Hashable, Sendable {
    let assetID: String
    let updatedAt: Date
    let derivative: MediaDerivative
    let targetPixels: MediaPixelSize?

    var bucketedThumbnail: Self {
        guard derivative == .thumbnail, let targetPixels else { return self }
        let side = max(targetPixels.width, targetPixels.height)
        let bucket = [128, 256, 512, 1024].first { $0 >= side } ?? 1024
        return .init(assetID: assetID, updatedAt: updatedAt, derivative: derivative,
                     targetPixels: .init(width: bucket, height: bucket))
    }

    func cacheKey(in scope: MediaAccountScope) -> String {
        let size = targetPixels.map { "\($0.width)x\($0.height)" } ?? "source"
        return [
            "remmich-v1", scope.serverIdentity, scope.userID, assetID,
            derivative.rawValue, updatedAt.ISO8601Format(), size,
        ].joined(separator: "|")
    }
}

nonisolated struct DownloadedMedia: Sendable {
    let fileURL: URL
    let suggestedFilename: String
    let mimeType: String?
    var resolvedURL: URL?
}
