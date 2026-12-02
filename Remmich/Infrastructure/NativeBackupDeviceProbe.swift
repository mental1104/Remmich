#if DEBUG
    import CryptoKit
    import Foundation
    import Photos
    import Synchronization
    import UIKit

    /// Creates one synthetic Photos item after ordinary UI consent. The production
    /// Photos observer, persistent queue and uploader perform all backup work.
    @MainActor final class NativeBackupDeviceProbe {
        private static var claimed = Set<UUID>()
        static func runIfRequested(backup: PhotoBackupController, manager: LibraryManagementController) async {
            let args = ProcessInfo.processInfo.arguments
            guard let flag = args.firstIndex(of: "-remmich-backup-fixture"), flag + 1 < args.count,
                  let run = UUID(uuidString: args[flag + 1]), claimed.insert(run).inserted else { return }
            let url = URL.documentsDirectory.appendingPathComponent("remmich-backup-fixture-\(run.uuidString).json")
            var report: [String: Any] = ["run": run.uuidString, "verified": false, "phase": "checkingConsent"]
            func save() throws {
                try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys]).write(to: url, options: .atomic)
            }
            // An uncertain prior creation is never repeated under the same identity.
            guard !FileManager.default.fileExists(atPath: url.path) else { return }
            do {
                try save()
                await backup.load(using: manager)
                guard backup.usesNativeLibrarySource, backup.nativeForegroundBackupEnabled,
                      PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized,
                      let scope = manager.savedAccountScope, let client = manager.client else { throw LibraryWriteError.unavailable }
                let owner = manager.generation
                func current() throws {
                    try Task.checkCancellation()
                    guard manager.generation == owner, manager.savedAccountScope == scope,
                          manager.client === client, backup.nativeForegroundBackupEnabled else { throw CancellationError() }
                }
                let image = UIGraphicsImageRenderer(size: CGSize(width: 256, height: 256)).image { context in
                    UIColor.systemIndigo.setFill(); context.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
                    ("Remmich backup check\n\(run.uuidString)" as NSString).draw(in: CGRect(x: 12, y: 24, width: 232, height: 208),
                                                                                 withAttributes: [.font: UIFont.systemFont(ofSize: 16), .foregroundColor: UIColor.white])
                }
                guard let bytes = image.pngData() else { throw LibraryWriteError.malformedResponse }
                let checksum = Data(Insecure.SHA1.hash(data: bytes)).base64EncodedString()
                report["expectedChecksum"] = checksum; report["byteCount"] = bytes.count
                report["phase"] = "creationIntent"; try current(); try save()
                let localID = Mutex<String?>(nil)
                let oldIdle = UIApplication.shared.isIdleTimerDisabled
                UIApplication.shared.isIdleTimerDisabled = true
                defer { UIApplication.shared.isIdleTimerDisabled = oldIdle }
                // PhotoKit 在自己的后台队列调用此闭包；显式 Sendable，避免继承外层 MainActor。
                // 仅捕获不可变图片字节/名称和线程安全的占位标识容器，不读取主线程状态。
                let createPhoto: @Sendable () -> Void = {
                    let request = PHAssetCreationRequest.forAsset()
                    let options = PHAssetResourceCreationOptions()
                    options.originalFilename = "Remmich-backup-check-\(run.uuidString).png"
                    request.addResource(with: .photo, data: bytes, options: options)
                    localID.withLock { $0 = request.placeholderForCreatedAsset?.localIdentifier }
                }
                try await PHPhotoLibrary.shared().performChanges(createPhoto)
                try current()
                guard let id = localID.withLock({ $0 }) else { throw LibraryWriteError.malformedResponse }
                report["localID"] = id; report["phase"] = "awaitingProductionBackup"; try save()
                let deadline = Date().addingTimeInterval(600)
                while Date() < deadline {
                    try current()
                    if let job = backup.jobs.first(where: { $0.source.localID == id }) {
                        report["jobStage"] = job.stage.rawValue
                        report["attempts"] = job.attempts
                        if job.stage == .completed {
                            guard job.primaryChecksum == checksum, !job.primaryWasDuplicate,
                                  let assetID = job.primaryAssetID else { throw LibraryWriteError.malformedResponse }
                            let fresh = try await client.localMediaAsset(assetID.uuidString)
                            try current()
                            guard fresh.id == assetID, fresh.ownerId == UUID(uuidString: scope.userID),
                                  fresh.checksum == checksum, fresh.type == "IMAGE", fresh.isTrashed == false,
                                  fresh.isOffline == false else { throw LibraryWriteError.malformedResponse }
                            report["remoteID"] = assetID.uuidString; report["verified"] = true
                            report["phase"] = "productionUploadAndFreshChecksumVerified"; try save(); return
                        }
                        if job.stage == .failed || job.stage == .paused || job.stage == .cancelled || job.stage == .existing {
                            report["phase"] = "productionBackupNeedsReview"; try save(); return
                        }
                    }
                    try save()
                    try await Task.sleep(for: .seconds(2))
                }
                report["phase"] = "productionBackupTimedOut"; try save()
            } catch {
                report["phase"] = error is CancellationError ? "cancelled" : "unverified"
                try? save()
            }
        }
    }
#endif
