import Testing
@testable import Remmich

@Suite("Shared Photos foreground screen lease", .serialized)
@MainActor struct PhotoLibraryIdleTimerLeaseTests {
    @Test(arguments: [false, true])
    func endingOneOfTwoOperationsDoesNotUndoTheOther(_ reverse: Bool) {
        let timer = SharedPhotosTestIdleTimer()
        let matching = PhotoLibraryIdleTimerLease(timer: timer), backup = PhotoLibraryIdleTimerLease(timer: timer)
        matching.acquire(); backup.acquire()
        if reverse {
            backup.release()
        } else {
            matching.release()
        }
        #expect(timer.isIdleTimerDisabled && timer.values == [true])
        if reverse {
            matching.release()
        } else {
            backup.release()
        }
        #expect(!timer.isIdleTimerDisabled && timer.values == [true, false])
    }

    @Test func releasesAreIdempotentAndTheOriginalUserSettingIsPreserved() {
        let timer = SharedPhotosTestIdleTimer(initial: true)
        let work = PhotoLibraryIdleTimerLease(timer: timer)
        work.acquire(); work.acquire(); work.release(); work.release()
        #expect(timer.isIdleTimerDisabled && timer.values == [true, true])
        timer.isIdleTimerDisabled = false
        let next = PhotoLibraryIdleTimerLease(timer: timer)
        next.acquire(); next.release()
        #expect(!timer.isIdleTimerDisabled)
    }

    @Test func independentScopesDoNotShareOwnership() {
        let a = SharedPhotosTestIdleTimer(), b = SharedPhotosTestIdleTimer()
        let first = PhotoLibraryIdleTimerLease(timer: a), second = PhotoLibraryIdleTimerLease(timer: b)
        first.acquire(); second.acquire(); first.release()
        #expect(!a.isIdleTimerDisabled && b.isIdleTimerDisabled)
        second.release()
        #expect(!b.isIdleTimerDisabled)
    }
}

@MainActor private final class SharedPhotosTestIdleTimer: LocalPhotoReconciliationIdleTiming {
    var values: [Bool] = []
    var isIdleTimerDisabled: Bool {
        didSet { values.append(isIdleTimerDisabled) }
    }

    init(initial: Bool = false) {
        isIdleTimerDisabled = initial
    }
}
