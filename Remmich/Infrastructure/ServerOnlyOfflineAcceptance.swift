#if DEBUG
    import Foundation
    import Nuke
    import UIKit

    /// Written only to the explicitly requested private Documents acceptance report.
    /// Never include error descriptions, request URLs, responses, or credentials.
    struct ThumbnailDiskProbeResult {
        let route: String?
        let failure: [String: String]?
        static func failed(_ category: String) -> Self {
            .init(route: nil, failure: ["category": category])
        }
    }

    enum ThumbnailProbeFailure {
        static func fields(_ error: any Error) -> [String: String] {
            let ns = error as NSError
            var value = ["domain": ns.domain, "code": String(ns.code)]
            if error is CancellationError {
                value["category"] = "cancelled"
            }
            if let pending = error as? LocalPhotoDisplayEvidencePending {
                switch pending {
                case .conflictingCloudIdentitySources: value["category"] = "conflictingCloudIdentitySources"
                case .rejectedIdentityMarker: value["category"] = "rejectedIdentityMarker"
                case .rejectedDisplayIdentity: value["category"] = "rejectedDisplayIdentity"
                case .displayAssociationPersistenceUnavailable: value["category"] = "displayAssociationPersistenceUnavailable"
                case .photoSourceNotConfirmed: value["category"] = "photoSourceNotConfirmed"
                }
            }
            if let nuke = error as? ImagePipeline.Error {
                switch nuke {
                case .dataMissingInCache: value["category"] = "diskMiss"
                case let .dataLoadingFailed(underlying):
                    value["category"] = "dataLoadingFailed"
                    let safe = fieldsLoading(underlying)
                    for (key, field) in safe {
                        value[key] = field
                    }
                case .dataIsEmpty: value["category"] = "emptyData"
                case .decoderNotRegistered: value["category"] = "decoderNotRegistered"
                case .decodingFailed: value["category"] = "decodingFailed"
                case .processingFailed: value["category"] = "processingFailed"
                case .imageRequestMissing: value["category"] = "imageRequestMissing"
                case .pipelineInvalidated: value["category"] = "pipelineInvalidated"
                case .dataDownloadExceededMaximumSize: value["category"] = "downloadSizeLimit"
                case .cancelled: value["category"] = "cancelled"
                }
            }
            return value
        }

        private static func fieldsLoading(_ error: any Error) -> [String: String] {
            let ns = error as NSError
            var fields = ["underlyingDomain": ns.domain, "underlyingCode": String(ns.code)]
            if let loader = error as? DataLoader.Error, case let .statusCodeUnacceptable(status) = loader {
                fields["httpStatus"] = String(status)
            }
            return fields
        }
    }

    /// A separate real-account client restores its normal persisted Photos policy
    /// with no active endpoint and an empty memory cache. Never clears the live cache,
    /// changes the live route, scans Photos, or starts a backup/download job.
    @MainActor enum ServerOnlyOfflineAcceptance {
        static func run(session: AccountSession, descriptors: [MediaRequestDescriptor]) async throws -> [String: Int] {
            let store = LocalPhotoDisplayReconciliationStore()
            let diagnostics = URL.temporaryDirectory.appendingPathComponent("offline-identity-" + UUID().uuidString + ".json")
            let matching = LocalMediaMatchController(inventory: PhotoKitDisplayReconciliationInventory(),
                                                     displayPersistence: LocalPhotoDisplayAssociationStore(reconciliationStore: store),
                                                     observeChanges: false, strictPhotoSourcePolicy: true,
                                                     reconciliationStore: store, reconciliationDiagnosticsURL: diagnostics)
            let reject = OfflineAcceptanceImageLoader()
            let offline = MediaLibraryController(imageDataLoader: reject, localMediaMatches: matching)
            offline.configure(session: session, activeEndpoint: nil)
            defer {
                // clearAll() also deletes the shared account's disk cache: do not use it here.
                offline.pipeline?.invalidate()
                matching.configure(using: offline.management, scope: nil)
                offline.exports.reset()
                try? FileManager.default.removeItem(at: diagnostics)
            }
            await matching.restoreAndRefresh(using: offline.management, scope: MediaAccountScope(session: session))?.value
            guard matching.requiresConfirmedPhotoSource, matching.sourcePolicyReady,
                  offline.activeAPIURL == nil, offline.management.client == nil,
                  let pipeline = offline.pipeline else { throw LocalPhotoDisplayEvidencePending.photoSourceNotConfirmed }
            var decoded = 0, serverOnly = 0
            for descriptor in descriptors {
                try Task.checkCancellation()
                guard descriptor.derivative == .thumbnail else { throw CancellationError() }
                let association = try await matching.resolveDisplayAssociation(assetID: descriptor.assetID, revision: descriptor.updatedAt,
                                                                               using: offline.management)
                guard association == nil, matching.permitsImmichFallback(assetID: descriptor.assetID, revision: descriptor.updatedAt),
                      let request = offline.imageRequest(for: descriptor) else { throw LocalPhotoDisplayEvidencePending.photoSourceNotConfirmed }
                serverOnly += 1
                let response = try await pipeline.imageTask(with: request).response
                if response.image.size.width > 0, response.image.size.height > 0 {
                    decoded += 1
                }
            }
            return ["decoded": decoded, "serverOnlyFactsRestored": serverOnly, "imageLoaderCalls": reject.calls,
                    "originalReaderCalls": offline.probeGridOriginalReadCount,
                    "activeEndpointAbsent": offline.activeAPIURL == nil ? 1 : 0,
                    "managementClientAbsent": offline.management.client == nil ? 1 : 0]
        }
    }

    private final class OfflineAcceptanceImageLoader: DataLoading, @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var calls: Int {
            lock.withLock { count }
        }

        func loadData(with _: URLRequest, didReceiveData _: @escaping @Sendable (Data, URLResponse) -> Void,
                      completion: @escaping @Sendable (Error?) -> Void) -> any Cancellable
        {
            lock.withLock { count += 1 }
            completion(URLError(.notConnectedToInternet))
            return OfflineAcceptanceCancellation()
        }
    }

    private struct OfflineAcceptanceCancellation: Cancellable {
        func cancel() {}
    }
#endif
