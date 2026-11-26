import Foundation

/// Each decision is about this exact source version. Existing history deliberately does not
/// become a completed original/Live Photo/RAW receipt, nor authorize album writes or deletion.
nonisolated enum PhotoBackupContinuityDecision: Equatable, Sendable {
    case existing, uploadNew, review
}

@MainActor protocol PhotoBackupContinuityChecking: Sendable {
    func decisions(for sources: [PhotoBackupSource], scope: MediaAccountScope, client: LibraryMutationClient,
                   check: @MainActor () throws -> Void) async throws -> [PhotoBackupSource: PhotoBackupContinuityDecision]
}

@MainActor struct PhotoBackupContinuityChecker: PhotoBackupContinuityChecking {
    let historyStore: PhotoBackupHistoryStore
    let reader: any LocalPhotoMetadataReading
    let cloudReader: any LocalPhotoMetadataReading
    init(historyStore: PhotoBackupHistoryStore = .init(), reader: (any LocalPhotoMetadataReading)? = nil) {
        self.historyStore = historyStore
        self.reader = reader ?? PhotoKitLocalPhotoMetadataReader(cloudIDs: { _ in [:] })
        cloudReader = reader ?? PhotoKitLocalPhotoMetadataReader()
    }

    func decisions(for sources: [PhotoBackupSource], scope: MediaAccountScope, client: LibraryMutationClient,
                   check: @MainActor () throws -> Void) async throws -> [PhotoBackupSource: PhotoBackupContinuityDecision]
    {
        try Task.checkCancellation(); try check()
        guard let history = try await historyStore.load(scope: scope) else { throw PhotoBackupContinuityError.missingHistory }
        try Task.checkCancellation(); try check()
        let byID = Dictionary(grouping: history.records, by: \.localID)
        let byCloud = Dictionary(grouping: history.records.filter { $0.cloudID != nil }, by: { $0.cloudID! })
        var decisions: [PhotoBackupSource: PhotoBackupContinuityDecision] = [:]
        var newCandidates: [PhotoBackupSource: String] = [:]
        // Finish every metadata/checksum batch before returning any permission to export.
        for start in stride(from: 0, to: sources.count, by: 64) {
            let batch = Array(sources[start ..< min(start + 64, sources.count)])
            let snapshots = try await reader.snapshots(for: batch.map(\.localID), validateContext: check)
            try Task.checkCancellation(); try check()
            var snapshotsByID = Dictionary(uniqueKeysWithValues: snapshots.map { ($0.identity.localIdentifier, $0) })
            // Same-phone local IDs resolve the great majority without even asking iCloud for IDs.
            let unresolved = batch.filter { byID[$0.localID] == nil }.map(\.localID)
            if !unresolved.isEmpty {
                let cloudSnapshots = try await cloudReader.snapshots(for: unresolved, validateContext: check)
                try Task.checkCancellation(); try check()
                for snapshot in cloudSnapshots {
                    snapshotsByID[snapshot.identity.localIdentifier] = snapshot
                }
            }
            var hashes: [PhotoBackupSource: String] = [:]
            for source in batch {
                decisions[source] = .review
                guard let snapshot = snapshotsByID[source.localID], Self.isCurrent(source, snapshot) else { continue }
                let direct = byID[source.localID] ?? []
                let candidates: [PhotoBackupHistory.Record] = if !direct.isEmpty {
                    direct
                } else if case let .resolved(cloud) = snapshot.cloudIdentity {
                    byCloud[cloud] ?? []
                } else {
                    []
                }
                if candidates.isEmpty {
                    // Historical gaps, changed local IDs and old imports never silently become new uploads.
                    // Only photos created AND modified after adoption can enter the new-item path.
                    if let created = snapshot.creationDate, let modified = source.modifiedAt,
                       created > history.adoptedAt, modified > history.adoptedAt,
                       case let .resolved(cloudID) = snapshot.cloudIdentity
                    {
                        newCandidates[source] = cloudID
                    }
                    continue
                }
                guard candidates.count == 1, let record = candidates.first,
                      Self.matches(record, snapshot: snapshot), let checksum = record.checksum,
                      let bytes = Data(base64Encoded: checksum), bytes.count == 20,
                      bytes.base64EncodedString() == checksum else { continue }
                hashes[source] = checksum
            }
            let unique = Array(Set(hashes.values)).sorted()
            let found = try await client.lookupBackupHistoryChecksums(unique)
            try Task.checkCancellation(); try check()
            for (source, hash) in hashes {
                // Missing, trashed or unknown server results NEVER fall back to downloading/reuploading history.
                if case .existing? = found[hash] {
                    decisions[source] = .existing
                }
            }
        }
        if !newCandidates.isEmpty {
            // Official Immich may have backed up a new photo since this export. Check live metadata once,
            // across the entire batch, before permitting original access. Unknown/full-stream failure stops all uploads.
            let records = try await client.localMediaMetadata(cloudIDs: Set(newCandidates.values))
            try Task.checkCancellation(); try check()
            let present = try Set(records.map { try JSONDecoder().decode(LocalMediaMobileMetadata.self, from: $0.value).cloudId })
            for (source, cloudID) in newCandidates where !present.contains(cloudID) {
                decisions[source] = .uploadNew
            }
        }
        try Task.checkCancellation(); try check()
        return decisions
    }

    static func isCurrent(_ source: PhotoBackupSource, _ snapshot: LocalPhotoSnapshot) -> Bool {
        source.localID == snapshot.identity.localIdentifier && source.modifiedAt == snapshot.identity.modificationDate
            && (source.kind == .video ? snapshot.identity.mediaKind == .video : snapshot.identity.mediaKind != .video)
    }

    static func matches(_ record: PhotoBackupHistory.Record, snapshot: LocalPhotoSnapshot) -> Bool {
        guard !record.conflict, let modified = snapshot.identity.modificationDate, let created = snapshot.creationDate,
              modified.timeIntervalSince1970.rounded(.towardZero) == record.modified.timeIntervalSince1970,
              created.timeIntervalSince1970.rounded(.towardZero) == record.created.timeIntervalSince1970,
              record.width == snapshot.pixelWidth, record.height == snapshot.pixelHeight,
              record.type == (snapshot.identity.mediaKind == .video ? 2 : 1) else { return false }
        // A single official checksum cannot prove both originals in a RAW+JPEG combination.
        return !snapshot.resources.contains { $0.role == .alternatePhoto }
    }
}
