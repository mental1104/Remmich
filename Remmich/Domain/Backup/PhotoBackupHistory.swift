import Foundation

/// Imported history is a lookup aid, never an upload receipt or permission to replay an old item.
nonisolated struct PhotoBackupHistory: Codable, Sendable {
    struct Record: Codable, Sendable {
        let localID: String
        let cloudID: String?
        let checksum: String?
        let modified: Date
        let created: Date
        let type: Int
        let width: Int
        let height: Int
        let conflict: Bool
    }

    let version: Int
    let namespace: String
    let adoptedAt: Date
    let records: [Record]
    let indexWarning: Bool
}

nonisolated enum PhotoBackupContinuityError: Error { case missingHistory, invalidExport, wrongAccount }
