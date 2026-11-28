import Foundation

/// Matching and original backup can overlap. Only the last foreground owner restores
/// the prior screen-idle setting; releasing one operation cannot put the other to sleep.
@MainActor final class PhotoLibraryIdleTimerLease {
    private struct Entry {
        let original: Bool
        var owners: Int
    }

    private static var entries: [ObjectIdentifier: Entry] = [:]
    private let timer: any LocalPhotoReconciliationIdleTiming
    private var acquired = false

    init(timer: any LocalPhotoReconciliationIdleTiming) {
        self.timer = timer
    }

    func acquire() {
        guard !acquired else { return }
        acquired = true
        let key = ObjectIdentifier(timer)
        if var entry = Self.entries[key] {
            entry.owners += 1
            Self.entries[key] = entry
        } else {
            Self.entries[key] = Entry(original: timer.isIdleTimerDisabled, owners: 1)
            timer.isIdleTimerDisabled = true
        }
    }

    /// Owners release explicitly in their task's defer, including cancellation/error paths.
    func release() {
        guard acquired else { return }
        acquired = false
        let key = ObjectIdentifier(timer)
        guard var entry = Self.entries[key] else { return }
        entry.owners -= 1
        if entry.owners == 0 {
            Self.entries.removeValue(forKey: key)
            timer.isIdleTimerDisabled = entry.original
        } else {
            Self.entries[key] = entry
        }
    }
}
