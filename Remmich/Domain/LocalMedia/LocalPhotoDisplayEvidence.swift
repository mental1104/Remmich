import Foundation

/// 本客户端独立元数据只声明完整Cloud ID关系；不能转换成mobile-app五元组或字节证明。
nonisolated struct LocalMediaDisplayCloudIdentity: Decodable, Hashable, Sendable {
    static let metadataKey = "remmich-icloud-match"
    let cloudID: String

    private enum CodingKeys: String, CodingKey { case version, method, iCloudId, byteVerified }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let cloudID = try values.decode(String.self, forKey: .iCloudId)
        guard try values.decode(Int.self, forKey: .version) == 1,
              try values.decode(String.self, forKey: .method) == "icloud-id",
              LocalMediaMobileMetadata.isUsableCloudID(cloudID), cloudID.utf8.count <= 4096
        else {
            throw LocalMediaMetadataError.invalidMetadata
        }
        // v1固定声明没有字节证明；不接受其他合同，也不授予任何字节验证能力。
        guard try values.decode(Bool.self, forKey: .byteVerified) == false else { throw LocalMediaMetadataError.invalidMetadata }
        self.cloudID = cloudID
    }
}

/// 已收到冲突/不可解析的身份声明时，保持待核查；不能让上层将其转换为本机不存在后换源。
nonisolated enum LocalPhotoDisplayEvidencePending: Error, Equatable, Sendable {
    case conflictingCloudIdentitySources, rejectedIdentityMarker, rejectedDisplayIdentity, displayAssociationPersistenceUnavailable
    case photoSourceNotConfirmed
}

/// 仅当前可见项的展示证据；两种来源保持分离，诊断只含固定匿名分类。
nonisolated struct LocalPhotoDisplayEvidenceRecord: Sendable {
    let remote: LocalMediaRemoteAsset
    let fullMetadataCandidates: [LocalMediaRemoteCandidate]
    let cloudIdentityCandidates: Set<LocalMediaDisplayCloudIdentity>
    let metadataDiagnostics: Set<String>
    /// Raw recognized-key presence, independent of successful parsing. Unknown fixture evidence defaults to conservative true.
    let hasPhotosIdentityDeclarations: Bool

    init(remote: LocalMediaRemoteAsset, fullMetadataCandidates: [LocalMediaRemoteCandidate],
         cloudIdentityCandidates: Set<LocalMediaDisplayCloudIdentity>, metadataDiagnostics: Set<String>,
         hasPhotosIdentityDeclarations: Bool = true)
    {
        self.remote = remote; self.fullMetadataCandidates = fullMetadataCandidates
        self.cloudIdentityCandidates = cloudIdentityCandidates; self.metadataDiagnostics = metadataDiagnostics
        self.hasPhotosIdentityDeclarations = hasPhotosIdentityDeclarations || !fullMetadataCandidates.isEmpty || !cloudIdentityCandidates.isEmpty
            || !metadataDiagnostics.isDisjoint(with: ["markerPresent", "mobileAppPresent", "backupOriginPresent"])
    }

    var cloudIDs: Set<String> {
        Set(fullMetadataCandidates.map(\.metadata.cloudId)).union(cloudIdentityCandidates.map(\.cloudID))
    }

    var hasConflictingIdentitySources: Bool {
        guard cloudIdentityCandidates.count <= 1 else { return true }
        guard let marker = cloudIdentityCandidates.first, !fullMetadataCandidates.isEmpty else { return false }
        return !fullMetadataCandidates.contains { $0.metadata.cloudId == marker.cloudID }
    }

    func displaySource(for cloudID: String) -> LocalMediaAssociation.Source? {
        if let candidate = fullMetadataCandidates.first(where: { $0.metadata.cloudId == cloudID && $0.source != .downloadReceipt }) {
            return candidate.source
        }
        if fullMetadataCandidates.contains(where: { $0.metadata.cloudId == cloudID && $0.source == .downloadReceipt && $0.downloadServerChecksum == remote.checksum }) {
            return .downloadReceipt
        }
        if cloudIdentityCandidates.contains(where: { $0.cloudID == cloudID }) {
            return .exactCloudIdentity
        }
        return nil
    }
}
