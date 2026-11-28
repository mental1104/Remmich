import SwiftUI

/// Opening this page observes saved jobs and requests small visible Photos previews.
/// The iCloud draft is edited here; starting originals and recovery remain explicit parent actions.
struct PhotoBackupQueueView: View {
    let controller: LibraryManagementController
    let backup: PhotoBackupController
    var retry: ((UUID) -> Void)?
    var cancel: ((UUID) -> Void)?
    @State private var thumbnails = PhotoBackupQueueThumbnailLoader.production()

    init(controller: LibraryManagementController, backup: PhotoBackupController,
         retry: ((UUID) -> Void)? = nil, cancel: ((UUID) -> Void)? = nil)
    {
        self.controller = controller; self.backup = backup; self.retry = retry; self.cancel = cancel
    }

    var body: some View {
        List {
            if let scope = backup.queue.accountScope, scope == controller.savedAccountScope {
                Section {
                    PhotoBackupQueueSummary(backup: backup)
                }
                if backup.queue.items.isEmpty {
                    ContentUnavailableView {
                        Label("No Backup Tasks", systemImage: "checkmark.icloud")
                    } description: {
                        Text("Start backup to check the current Photos library and prepare tasks. Opening this page does not read or upload originals.")
                    }
                    .listRowBackground(Color.clear)
                } else {
                    Section {
                        ForEach(backup.queue.items) { item in
                            PhotoBackupQueueRow(item: item, scope: scope, controller: controller, backup: backup,
                                                thumbnails: thumbnails, retry: retry, cancel: cancel)
                        }
                    } header: {
                        Text("Tasks")
                    } footer: {
                        Text("Originals are downloaded from Photos or iCloud only after backup starts. Checksums are checked on Immich before upload; duplicates keep the existing server item.")
                    }
                }
            } else {
                ProgressView("Loading Backup Queue")
            }
        }
        .navigationTitle("Backup Queue")
        .accessibilityIdentifier("photo-backup-queue")
    }
}

/// Status changes invalidate this small section instead of rebuilding the queue's row hierarchy.
private struct PhotoBackupQueueSummary: View {
    let backup: PhotoBackupController

    var body: some View {
        @Bindable var settings = backup
        VStack(alignment: .leading, spacing: 10) {
            Text(backup.status).font(.headline)
            Text(backup.continuityStatus).font(.footnote).foregroundStyle(.secondary)
            Toggle("iCloud Original Downloads", isOn: $settings.allowCloud)
                .disabled(backup.running || backup.configuringAutomatic)
                .accessibilityIdentifier("backup-queue-allow-icloud-originals")
            PhotoBackupQueueProgress(backup: backup)
            HStack(alignment: .top) {
                count("Total", backup.queue.total)
                Spacer(minLength: 8)
                count("Pending", backup.queue.pending)
                Spacer(minLength: 8)
                count("Completed", backup.queue.completed)
                Spacer(minLength: 8)
                count("Needs Review", backup.queue.failed)
            }
        }
        .padding(.vertical, 4)
        .accessibilityIdentifier("photo-backup-queue-summary")
    }

    private func count(_ title: String, _ value: Int) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value, format: .number).font(.headline).monospacedDigit()
            Text(L10n.string(title)).font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Counts represent the current metadata phase or completed logical tasks, never uploaded bytes.
struct PhotoBackupQueueProgress: View {
    let backup: PhotoBackupController

    var body: some View {
        if backup.preparingNativeSources {
            LabeledContent("Current Stage") { Text("Scanning Photos Library") }
            if backup.nativeScanTotal > 0 {
                ProgressView(value: Double(min(backup.nativeScanDone, backup.nativeScanTotal)), total: Double(backup.nativeScanTotal))
                Text("\(backup.nativeScanDone.formatted()) / \(backup.nativeScanTotal.formatted())")
                    .font(.caption).monospacedDigit()
                    .accessibilityIdentifier("backup-native-scan-progress")
            } else {
                ProgressView("Scanning Photos Library")
            }
        } else if backup.preflighting {
            LabeledContent("Current Stage") { Text("Checking Server Matches") }
            if backup.phaseTotal > 0 {
                ProgressView(value: Double(min(backup.phaseDone, backup.phaseTotal)), total: Double(backup.phaseTotal))
                Text("\(backup.phaseDone.formatted()) / \(backup.phaseTotal.formatted())")
                    .font(.caption).monospacedDigit()
            } else {
                ProgressView("Checking Server Matches")
            }
        } else if let stage = backup.queue.currentStage {
            LabeledContent("Current Stage") { Text(photoBackupQueueStageTitle(stage)) }
            if backup.running, let fraction = backup.progressFraction {
                ProgressView(value: fraction, total: 1)
            }
        } else if backup.running || backup.configuringAutomatic {
            ProgressView("Preparing Backup")
        }
    }
}

private struct PhotoBackupQueueRow: View {
    let item: PhotoBackupQueueItem
    let scope: MediaAccountScope
    let controller: LibraryManagementController
    let backup: PhotoBackupController
    let thumbnails: PhotoBackupQueueThumbnailLoader
    let retry: ((UUID) -> Void)?
    let cancel: ((UUID) -> Void)?

    var body: some View {
        let job = item.job
        HStack(alignment: .center, spacing: 12) {
            PhotoBackupQueueThumbnail(source: job.source, scope: scope, controller: controller, loader: thumbnails)
            VStack(alignment: .leading, spacing: 5) {
                Text(photoBackupQueueKindTitle(job.source.kind)).font(.subheadline.weight(.semibold))
                HStack(spacing: 6) {
                    if job.stage.isInFlight {
                        ProgressView().controlSize(.mini)
                    }
                    Text(job.stage == .completed && (job.primaryWasDuplicate || (job.rawReceipt?.duplicate == true && job.jpegReceipt?.duplicate == true)) ? L10n.string("Matched on Server") : photoBackupQueueStageTitle(job.stage)).font(.footnote)
                        .foregroundStyle(job.stage == .failed ? Color.orange : .secondary)
                }
                if let failure = job.failure {
                    Text(L10n.string(failure.message)).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            if job.stage == .completed || job.stage == .existing {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            }
        }
        .padding(.vertical, 3)
        .accessibilityIdentifier("photo-backup-queue-item-\(item.id)")
        .contextMenu {
            if [.queued, .paused, .failed].contains(job.stage) {
                if let retry {
                    Button("Retry This Item") { retry(job.id) }
                        .disabled(actionsDisabled)
                }
                if let cancel {
                    Button("Cancel Task", role: .destructive) { cancel(job.id) }
                        .disabled(actionsDisabled)
                }
            }
        }
    }

    private var actionsDisabled: Bool {
        backup.running || backup.configuringAutomatic || backup.requiresSelectionScan || controller.busy
    }
}

private func photoBackupQueueKindTitle(_ kind: PhotoBackupSource.Kind) -> String {
    switch kind {
    case .photo: L10n.string("Photo")
    case .video: L10n.string("Video")
    case .livePhoto: L10n.string("Live Photo")
    case .rawJPEG: L10n.string("RAW + JPEG")
    }
}

private func photoBackupQueueStageTitle(_ stage: PhotoBackupJob.Stage) -> String {
    switch stage {
    case .queued: L10n.string("Waiting for Duplicate Check")
    case .exporting: L10n.string("Preparing Original")
    case .uploadingMotion: L10n.string("Uploading Live Photo Video")
    case .uploadingPrimary: L10n.string("Checking or Uploading Original")
    case .verifying: L10n.string("Verifying")
    case .paused: L10n.string("Paused")
    case .failed: L10n.string("Needs Review")
    case .cancelled: L10n.string("Cancelled")
    case .completed: L10n.string("Uploaded")
    case .existing: L10n.string("Matched on Server")
    }
}
