import Foundation

/// The Photos history cursor and current original-work candidates form one durable checkpoint.
/// Matched library items need no resource inventory here; their display proofs live separately.
nonisolated struct PhotoBackupNativeCheckpoint: Codable, Equatable, Sendable {
    let version: Int
    let namespace: String
    let token: Data
    let candidates: [PhotoBackupSource]
    let libraryCount: Int

    init(namespace: String, token: Data, candidates: [PhotoBackupSource], libraryCount: Int) {
        version = 1
        self.namespace = namespace
        self.token = token
        self.candidates = candidates
        self.libraryCount = libraryCount
    }

    func validate(namespace: String) throws {
        guard version == 1, self.namespace == namespace, !token.isEmpty, token.count <= 1_048_576,
              libraryCount >= 0, candidates.count <= libraryCount,
              Set(candidates.map(\.localID)).count == candidates.count,
              candidates.allSatisfy({ !$0.localID.isEmpty }) else { throw PhotoBackupStateError.invalidJournal }
    }

    /// Changed IDs replace their previous source versions; deleted/unsupported IDs have no replacement.
    /// An empty delta retains the exact candidate set, including work paused on entering the background.
    func applying(affectedIDs: Set<String>, replacements: [PhotoBackupSource], token: Data,
                  libraryCount: Int) throws -> Self
    {
        guard Set(replacements.map(\.localID)).isSubset(of: affectedIDs) else { throw PhotoBackupStateError.invalidJournal }
        let next = Self(namespace: namespace, token: token,
                        candidates: candidates.filter { !affectedIDs.contains($0.localID) } + replacements,
                        libraryCount: libraryCount)
        try next.validate(namespace: namespace)
        return next
    }

    func scan() throws -> PhotoBackupLibraryScan {
        try .plan(candidates.map { .init(source: $0, capturedAt: nil) })
    }
}
