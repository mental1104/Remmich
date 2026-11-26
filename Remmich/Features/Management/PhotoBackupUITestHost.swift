#if DEBUG
    import SwiftUI

    /// Explicit DEBUG-only presentation harness. Never configures the real app session.
    struct PhotoBackupUITestHost: View {
        static var enabled: Bool {
            ProcessInfo.processInfo.arguments.contains("-ui-testing-backup")
        }

        private let manager: LibraryManagementController
        private let backup: PhotoBackupController
        private let sync: PhotoBackupAlbumSyncController
        private let automatic: PhotoBackupAlbumAutomation

        init() {
            let arguments = ProcessInfo.processInfo.arguments
            let mode = arguments.first { $0.hasPrefix("-backup-state=") }.map { String($0.dropFirst("-backup-state=".count)) } ?? "pending"
            let root = FileManager.default.temporaryDirectory.appending(path: "backup-ui-\(UUID())")
            let store = SQLiteLibraryIndexStore(databaseURL: root.appending(path: "index.sqlite"))
            let manager = LibraryManagementController()
            if mode != "unconfigured" {
                let url = URL(string: "https://backup-ui.invalid/api")!
                let session = AccountSession(apiURL: url, accessToken: "synthetic", userID: "fixture", userEmail: "fixture@example.invalid", name: "Fixture", isAdmin: false, serverVersion: .init(major: 3, minor: 4, patch: 2, prerelease: nil))
                manager.configure(session: session, endpoint: url)
            }
            let backup = PhotoBackupController.uiFixture(mode, store: store, scope: manager.backupScope)
            let matching = LocalMediaMatchController(observeChanges: false)
            let sync = PhotoBackupAlbumSyncController(matching: matching, store: store, observeChanges: false)
            sync.configureUIFixture(scope: manager.backupScope)
            self.manager = manager; self.backup = backup; self.sync = sync
            automatic = PhotoBackupAlbumAutomation(sync: sync, backup: backup, matching: matching, store: store, observePhotos: false)
        }

        var body: some View {
            PhotoBackupView(controller: manager, backup: backup, albumSync: sync, albumAutomation: automatic)
                .environment(\.dynamicTypeSize, ProcessInfo.processInfo.arguments.contains("-ui-testing-backup-large-type") ? .accessibility3 : .large)
        }
    }
#endif
