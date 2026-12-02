#if DEBUG
    import Foundation

    /// One explicitly launched recovery for this goal's unintended server-generated album backfill row.
    /// Expected values come from a private read-only audit, never from a guessed session or a broad reset.
    nonisolated struct LocalSearchCheckpointRepair: Decodable, Sendable {
        let run: UUID
        let expectedAlbumAck: String
        let expectedOriginalAcks: [String]

        func validate() throws {
            let albumParts = expectedAlbumAck.split(separator: "|", omittingEmptySubsequences: false)
            guard albumParts.count == 3, albumParts[0] == "AlbumToAssetBackfillV1",
                  UUID(uuidString: String(albumParts[1])) != nil, albumParts[2] == "complete", expectedAlbumAck.utf8.count <= 512,
                  expectedOriginalAcks.count == 2, Set(expectedOriginalAcks).count == 2,
                  Set(expectedOriginalAcks.map { String($0.prefix(while: { $0 != "|" })) }) == ["AssetMetadataV1", "SyncCompleteV1"],
                  expectedOriginalAcks.allSatisfy({ value in
                      let parts = value.split(separator: "|", omittingEmptySubsequences: false)
                      return value.utf8.count <= 512 && parts.count == 2 && UUID(uuidString: String(parts[1])) != nil
                  }) else { throw LocalSearchFailure.invalidSnapshot }
        }
    }
#endif
