import Photos
import SwiftUI
import UIKit

/// Queue previews have only a device-local Photos source. They never use an Immich asset ID,
/// original-image request, resource exporter or backup receipt.
struct PhotoBackupQueueThumbnail: View {
    let source: PhotoBackupSource
    let scope: MediaAccountScope
    let controller: LibraryManagementController
    let loader: PhotoBackupQueueThumbnailLoader
    @Environment(\.displayScale) private var displayScale
    @Environment(\.scenePhase) private var scenePhase
    @State private var image: UIImage?
    @State private var unavailable = false

    private struct ReadKey: Hashable {
        let localID: String
        let modifiedAt: Date?
        let kind: String
        let owner: UUID
        let namespace: String?
        let pixels: Int
        let active: Bool
        let authorization: Int
    }

    var body: some View {
        let owner = controller.generation
        let pixels = max(1, min(256, Int((56 * displayScale).rounded())))
        let key = ReadKey(localID: source.localID, modifiedAt: source.modifiedAt, kind: source.kind.rawValue,
                          owner: owner, namespace: scope.cacheNamespace, pixels: pixels,
                          active: scenePhase == .active, authorization: loader.authorizationStatus.rawValue)
        ZStack {
            RoundedRectangle(cornerRadius: 8).fill(.quaternary)
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else if unavailable {
                Image(systemName: "photo.badge.exclamationmark").foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(width: 56, height: 56)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel(L10n.string(unavailable ? "Preview unavailable" : "Local Photos preview"))
        .task(id: key) {
            image = nil; unavailable = false
            guard key.active, controller.savedAccountScope == scope else { return }
            do {
                let value = try await loader.thumbnail(for: source, pixels: pixels, expectedScope: scope,
                                                       currentScope: { controller.savedAccountScope })
                {
                    try Task.checkCancellation()
                    guard controller.generation == owner, controller.savedAccountScope == scope else {
                        throw CancellationError()
                    }
                }
                try Task.checkCancellation()
                guard controller.generation == owner, controller.savedAccountScope == scope else { return }
                image = value; unavailable = value == nil
            } catch is CancellationError {
                // An outgoing row, account or background transition cannot publish late pixels.
            } catch {
                guard !Task.isCancelled else { return }
                image = nil; unavailable = true
            }
        }
        .onDisappear { image = nil }
    }
}

nonisolated enum PhotoBackupQueueThumbnailError: Error, Equatable {
    case permission, sourceChanged, unavailable
}

/// One page shares the async PhotoKit observation batcher and a four-read FIFO. Offscreen rows
/// cancel their tasks and release their bitmaps; no whole-queue image warming or sidecar is created.
@MainActor
final class PhotoBackupQueueThumbnailLoader {
    static func production() -> PhotoBackupQueueThumbnailLoader {
        #if DEBUG
            .init(diagnosticsURL: URL.applicationSupportDirectory.appendingPathComponent("backup-queue-thumbnail-debug.json"))
        #else
            .init()
        #endif
    }

    private let diagnosticsURL: URL?
    private let diagnosticSession = UUID()
    private var actualThumbnailRequests = 0
    private var deliveredThumbnails = 0
    private var emptyThumbnailResults = 0
    private var maximumRequestedPixels = 0
    private var maximumActiveReads = 0
    private nonisolated static let diagnosticWriter = DispatchQueue(label: "Remmich.BackupQueueThumbnailDiagnostics", qos: .utility)
    private let reader: any LocalPhotoMediaReading
    private let authorization: @MainActor () -> PHAuthorizationStatus
    private let maximumReads: Int
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, any Error>
    }

    private var waiters: [Waiter] = []
    private(set) var activeReadCount = 0
    var waitingReadCount: Int {
        waiters.count
    }

    var authorizationStatus: PHAuthorizationStatus {
        authorization()
    }

    init(reader: any LocalPhotoMediaReading = PhotoKitLocalPhotoMediaReader(),
         authorization: @escaping @MainActor () -> PHAuthorizationStatus = { PHPhotoLibrary.authorizationStatus(for: .readWrite) },
         maximumReads: Int = 4, diagnosticsURL: URL? = nil)
    {
        self.diagnosticsURL = diagnosticsURL
        self.reader = reader; self.authorization = authorization; self.maximumReads = min(4, max(1, maximumReads))
    }

    func thumbnail(for source: PhotoBackupSource, pixels: Int, expectedScope: MediaAccountScope,
                   currentScope: @escaping @MainActor () -> MediaAccountScope?,
                   validateContext: @escaping @MainActor () throws -> Void) async throws -> UIImage?
    {
        let access = authorization()
        guard access == .authorized || access == .limited else { throw PhotoBackupQueueThumbnailError.permission }
        guard !source.localID.isEmpty, let modified = source.modifiedAt, modified.timeIntervalSince1970.isFinite else {
            throw PhotoBackupQueueThumbnailError.unavailable
        }
        let kind: LocalPhotoIdentity.MediaKind = switch source.kind {
        case .photo, .rawJPEG: .image
        case .video: .video
        case .livePhoto: .livePhoto
        }
        let expected = LocalPhotoIdentity(localIdentifier: source.localID, modificationDate: modified, mediaKind: kind)
        let validate: @MainActor () throws -> Void = {
            try Task.checkCancellation(); try validateContext()
            guard currentScope() == expectedScope else { throw CancellationError() }
            guard self.authorization() == access else { throw PhotoBackupQueueThumbnailError.permission }
        }
        try validate()
        try await acquire()
        defer { release(); writeDiagnostics() }
        try validate()
        // The saved task version is not silently replaced by a newer Photos edit.
        guard try await reader.currentIdentityAsync(for: expected, validateContext: validate) == expected else {
            throw PhotoBackupQueueThumbnailError.sourceChanged
        }
        try validate()
        let side = max(1, min(256, pixels))
        actualThumbnailRequests += 1
        maximumRequestedPixels = max(maximumRequestedPixels, side)
        maximumActiveReads = max(maximumActiveReads, activeReadCount)
        let image = try await reader.thumbnail(for: expected, targetPixels: .init(width: side, height: side), validateContext: validate)
        try validate()
        guard try await reader.currentIdentityAsync(for: expected, validateContext: validate) == expected else {
            throw PhotoBackupQueueThumbnailError.sourceChanged
        }
        try validate()
        if image == nil {
            emptyThumbnailResults += 1
        } else {
            deliveredThumbnails += 1
        }
        return image
    }

    private func writeDiagnostics() {
        #if DEBUG
            guard let diagnosticsURL else { return }
            let snapshot: [String: Any] = ["session": diagnosticSession.uuidString, "recordedAt": Date().timeIntervalSince1970,
                                           "actualThumbnailRequests": actualThumbnailRequests, "deliveredThumbnails": deliveredThumbnails,
                                           "emptyThumbnailResults": emptyThumbnailResults, "maximumRequestedPixels": maximumRequestedPixels,
                                           "maximumActiveReads": maximumActiveReads,
                                           "meaning": "Local Photos thumbnail calls, not original reads or network-transfer counts."]
            guard let data = try? JSONSerialization.data(withJSONObject: snapshot, options: [.sortedKeys]) else { return }
            Self.diagnosticWriter.async {
                try? FileManager.default.createDirectory(at: diagnosticsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? data.write(to: diagnosticsURL, options: .atomic)
            }
        #endif
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        if activeReadCount < maximumReads {
            activeReadCount += 1
            return
        }
        guard waiters.count < 64 else { throw PhotoBackupQueueThumbnailError.unavailable }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                waiters.append(.init(id: id, continuation: continuation))
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
    }

    private func release() {
        if !waiters.isEmpty {
            // Transfer this existing permit; a concurrently cancelled recipient releases it in defer.
            waiters.removeFirst().continuation.resume()
        } else {
            activeReadCount -= 1
        }
    }
}
