import Foundation
import Photos

/// Public persistent Photos history, not an in-memory observer or a timestamp predicate.
/// No original/thumbnail requests; PHAssetResource metadata is read only for changed IDs.
nonisolated enum PhotoKitBackupChangeReader {
    struct Result: Sendable {
        let token: Data?
        let baselineReason: String?
        let affectedIDs: Set<String>
        let assets: [PhotoBackupScannedAsset]
        let libraryCount: Int
    }

    @concurrent static func read(since checkpoint: PhotoBackupNativeCheckpoint?,
                                 validate: @escaping @MainActor @Sendable () throws -> Void) async throws -> Result
    {
        try Task.checkCancellation(); try await validate()
        let authorization = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard authorization == .authorized || authorization == .limited else { throw LocalMediaMetadataError.permission }
        // Limited-selection grants can change without asset edits. Never reuse a full-access cursor there.
        guard authorization == .authorized else {
            return .init(token: nil, baselineReason: "limitedAuthorization", affectedIDs: [], assets: [], libraryCount: 0)
        }
        let library = PHPhotoLibrary.shared()
        // Capture before reading. Changes racing this read may replay next time, but cannot be skipped.
        let boundary = try NSKeyedArchiver.archivedData(withRootObject: library.currentChangeToken, requiringSecureCoding: true)
        guard let checkpoint else {
            return .init(token: boundary, baselineReason: "missingCheckpoint", affectedIDs: [], assets: [], libraryCount: 0)
        }
        let oldToken: PHPersistentChangeToken?
        do { oldToken = try NSKeyedUnarchiver.unarchivedObject(ofClass: PHPersistentChangeToken.self, from: checkpoint.token) }
        catch { return .init(token: boundary, baselineReason: "invalidToken", affectedIDs: [], assets: [], libraryCount: 0) }
        guard let oldToken else {
            return .init(token: boundary, baselineReason: "invalidToken", affectedIDs: [], assets: [], libraryCount: 0)
        }
        var affected: Set<String> = []
        do {
            for change in try library.fetchPersistentChanges(since: oldToken) {
                try Task.checkCancellation()
                let details = try change.changeDetails(for: .asset)
                affected.formUnion(details.insertedLocalIdentifiers)
                affected.formUnion(details.updatedLocalIdentifiers)
                affected.formUnion(details.deletedLocalIdentifiers)
            }
        } catch {
            let value = error as NSError
            guard value.domain == PHPhotosErrorDomain,
                  [PHPhotosError.Code.persistentChangeTokenExpired.rawValue,
                   PHPhotosError.Code.persistentChangeDetailsUnavailable.rawValue].contains(value.code) else { throw error }
            return .init(token: boundary, baselineReason: "historyUnavailable", affectedIDs: [], assets: [], libraryCount: 0)
        }
        let ids = affected.sorted()
        var values: [PhotoBackupScannedAsset] = []
        for start in stride(from: 0, to: ids.count, by: 64) {
            try Task.checkCancellation(); try await validate()
            let batch = Array(ids[start ..< min(start + 64, ids.count)])
            let options = PHFetchOptions()
            options.includeHiddenAssets = true; options.includeAllBurstAssets = true
            let fetched = PHAsset.fetchAssets(withLocalIdentifiers: batch, options: options)
            for index in 0 ..< fetched.count {
                autoreleasepool {
                    let asset = fetched.object(at: index)
                    guard asset.mediaType == .image || asset.mediaType == .video else { return }
                    values.append(.init(source: PhotoKitBackupResourceExporter.source(for: asset), capturedAt: asset.creationDate))
                }
            }
        }
        // Fetch results are lazy; count does not enumerate 90,000 assets or read their resource metadata.
        let options = PHFetchOptions()
        options.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d", PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        options.includeHiddenAssets = true; options.includeAllBurstAssets = true
        let count = PHAsset.fetchAssets(with: options).count
        try Task.checkCancellation(); try await validate()
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == authorization else { throw LocalMediaMetadataError.permission }
        return .init(token: boundary, baselineReason: nil, affectedIDs: affected, assets: values, libraryCount: count)
    }
}
