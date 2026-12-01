import CryptoKit
import Foundation

/// An imported representation, never a claim that its bytes equal the server original.
/// One immutable import ID per export job; cloud aliases are additional per-ID records.
nonisolated struct MediaDownloadOrigin: Codable, Equatable, Sendable {
    static let keyPrefix = "remmich-download-origin-"
    let version: Int
    let importID: UUID
    let assetID: UUID
    let ownerID: UUID
    let remoteRevision: Date
    let serverChecksum: String
    let representationChecksum: String
    let motionChecksum: String?
    var motionAssetID: UUID? = nil
    var serverMotionChecksum: String? = nil
    let tier: MediaExportTier
    let video: Bool
    var metadata: LocalMediaMobileMetadata?

    var key: String {
        let base = Self.keyPrefix + importID.uuidString.lowercased()
        guard let metadata else { return base }
        return Self.keyPrefix + SHA256.hash(data: Data((importID.uuidString.lowercased() + "|" + metadata.cloudId).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    func validate() throws {
        guard version == 1, remoteRevision.timeIntervalSince1970.isFinite, [serverChecksum, representationChecksum].allSatisfy(Self.validChecksum),
              motionChecksum.map(Self.validChecksum) ?? true,
              motionChecksum == nil || (!video && tier == .original),
              (motionChecksum == nil) == (motionAssetID == nil),
              (motionChecksum == nil) == (serverMotionChecksum == nil),
              serverMotionChecksum.map(Self.validChecksum) ?? true,
              tier != .original || (representationChecksum == serverChecksum && motionChecksum == serverMotionChecksum) else { throw LocalMediaMetadataError.invalidMetadata }
        if let metadata {
            _ = try JSONDecoder().decode(LocalMediaMobileMetadata.self, from: JSONEncoder().encode(metadata))
        }
    }

    static func marker(in name: String) -> Bool {
        name.lowercased().hasPrefix("remmich-import-")
    }

    static func importID(in name: String) -> UUID? {
        guard marker(in: name) else { return nil }
        return UUID(uuidString: String(name.dropFirst("remmich-import-".count).prefix(36)))
    }

    static func assetID(in name: String) -> UUID? {
        guard importID(in: name) != nil else { return nil }
        return UUID(uuidString: String(name.dropFirst("remmich-import-".count + 37).prefix(36)))
    }

    var filenamePrefix: String {
        "remmich-import-" + importID.uuidString.lowercased() + "-" + assetID.uuidString.lowercased() + "-"
    }

    static func validChecksum(_ value: String) -> Bool {
        guard let bytes = Data(base64Encoded: value) else { return false }
        return bytes.count == 20 && bytes.base64EncodedString() == value
    }
}

/// Local state is separate from the shared origin: local IDs never cross devices.
nonisolated struct MediaDownloadBinding: Codable, Equatable, Sendable {
    var origin: MediaDownloadOrigin
    let photosID: String
    var modifiedAt: Date?
    var kind: String?
    var identity: LocalPhotoIdentity? {
        guard let modifiedAt, let kind else { return nil }
        let mediaKind: LocalPhotoIdentity.MediaKind
        switch kind { case "image": mediaKind = .image; case "video": mediaKind = .video; case "livePhoto": mediaKind = .livePhoto; default: return nil }
        return .init(localIdentifier: photosID, modificationDate: modifiedAt, mediaKind: mediaKind)
    }

    var cloudPublished: Bool
}
