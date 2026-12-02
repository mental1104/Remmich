import Photos
import SwiftUI

/// A point-in-time presence check for the selected item. It never uploads or starts backup.
/// Negative hash lookup is scoped to the signed-in account; unavailable bytes remain unknown.
struct AssetStoragePresenceView: View {
    let media: MediaLibraryController
    let asset: TimelineAssetSummary
    @State private var result = Presence.checking
    @State private var stillOnly = false
    @State private var retry = 0

    private enum Presence: String {
        case checking, both, phoneOnly, remoteUnlinked, unknown
        var title: String {
            switch self {
            case .checking: "Checking storage presence…"
            case .both: "In Photos and Immich"
            case .phoneOnly: "In Photos; no identical original in this account"
            case .remoteUnlinked: "In Immich; Photos association not confirmed"
            case .unknown: "Storage presence not confirmed"
            }
        }

        var symbol: String {
            switch self {
            case .checking: "ellipsis"
            case .both: "checkmark.circle"
            case .phoneOnly: "photo"
            case .remoteUnlinked: "cloud"
            case .unknown: "questionmark.circle"
            }
        }
    }

    private var remote: MediaLibraryController {
        media.storagePresenceOwner ?? media
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Storage presence").font(.headline).accessibilityAddTraits(.isHeader)
            Label(L10n.string(result.title), systemImage: result.symbol)
            if stillOnly {
                Text("The still image was checked. Live Photo motion is not verified.").font(.caption)
            }
            Text("Presence is separate from a completed backup receipt.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Check again") { retry += 1 }
                .disabled(result == .checking)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
        .accessibilityIdentifier("asset-storage-presence")
        .task(id: "\(asset.id)|\(asset.thumbnailRevision)|\(remote.playbackSessionGeneration)|\(remote.management.generation)|\(retry)") {
            await check()
        }
    }

    @MainActor private func check() async {
        result = .checking
        stillOnly = false
        let remote = remote
        let owner = remote.management.generation
        let scope = remote.scope
        let login = remote.playbackSessionGeneration
        let permission = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        var diagnosticPhase = "context"
        defer {
            #if DEBUG
                if remote.scope == scope, remote.management.generation == owner,
                   remote.playbackSessionGeneration == login, !Task.isCancelled
                {
                    let value: [String: Any] = ["state": result.rawValue, "phase": diagnosticPhase,
                                                "stillOnly": stillOnly, "uploads": 0,
                                                "recordedAt": Date().timeIntervalSince1970]
                    if let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]) {
                        try? data.write(to: URL.documentsDirectory.appendingPathComponent("remmich-storage-presence-diagnostics.json"), options: .atomic)
                    }
                }
            #endif
        }
        let validate: @MainActor () throws -> Void = {
            try Task.checkCancellation()
            guard scope != nil, remote.scope == scope, media.scope == scope,
                  remote.management.generation == owner, remote.playbackSessionGeneration == login,
                  PHPhotoLibrary.authorizationStatus(for: .readWrite) == permission else { throw CancellationError() }
        }
        do {
            try validate()
            if let library = media.savedPhotosLibrary {
                diagnosticPhase = "localItemAndClient"
                guard let item = library.item(timelineID: asset.id), let client = remote.management.client else {
                    result = .unknown; return
                }
                let reader = PhotoKitLocalPhotoMetadataReader()
                diagnosticPhase = "photoMetadata"
                let snapshots = try await reader.snapshots(for: [item.id], validateContext: validate)
                try validate()
                guard snapshots.count == 1, let expected = snapshots.first,
                      expected.identity.modificationDate == item.revision else { result = .unknown; return }
                diagnosticPhase = "currentResource"
                let checksum = try await PhotoKitCurrentResourceChecksumReader().checksum(for: expected, validateContext: validate)
                try validate()
                guard case let .verified(proof) = checksum else {
                    if case let .insufficient(reason) = checksum {
                        diagnosticPhase = "local:" + String(describing: reason)
                    }
                    result = .unknown; return
                }
                let query = LocalMediaChecksumQuery(digest: proof.digest)
                diagnosticPhase = "accountDuplicateLookup"
                let matches = try await client.lookupLocalMediaChecksums([query])
                try validate()
                guard matches.count == 1, let match = matches.first, match.id == query.id else { result = .unknown; return }
                var accepted = Presence.unknown
                switch match.outcome {
                case .noMatch:
                    accepted = .phoneOnly
                case let .existing(id):
                    diagnosticPhase = "freshRemoteAssociation"
                    let fresh = try await client.localMediaAsset(id.uuidString.lowercased())
                    try validate()
                    if LocalMediaAssociation.verified(remote: fresh, requestedID: id, ownerID: client.userID,
                                                      local: expected.identity, source: .checksum,
                                                      expectedChecksum: proof.digest.sha1Base64) != nil
                    {
                        accepted = .both
                    }
                case .trashed: break
                }
                if accepted != .unknown {
                    diagnosticPhase = "revalidatePhotoVersion"
                }
                let latest = try await reader.snapshots(for: [item.id], validateContext: validate)
                try validate()
                guard latest.count == 1, latest[0].withCloudIdentity(.unavailable) == expected.withCloudIdentity(.unavailable) else {
                    result = .unknown; return
                }
                stillOnly = expected.identity.mediaKind == .livePhoto
                result = accepted
                if accepted != .unknown {
                    diagnosticPhase = "complete"
                }
            } else {
                diagnosticPhase = "remoteSelectionAssociation"
                await remote.prepareSelectionPresence([asset])
                try validate()
                switch remote.selectionPresence(for: asset) {
                case .photos: result = .both
                case .immichUnlinked: result = .remoteUnlinked
                case .pending: result = .unknown
                }
            }

        } catch is CancellationError {
            // A retired account/page cannot publish a late result.
        } catch {
            diagnosticPhase += error is LocalPhotoChecksumError ? ":photoProofError" : error is LibraryWriteError ? ":remoteRequestError" : ":error"
            result = .unknown
        }
    }
}
