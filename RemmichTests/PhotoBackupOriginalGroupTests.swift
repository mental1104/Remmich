import Foundation
import Testing
@testable import Remmich

@Suite("Original resources preserve Photos presentation identity")
struct PhotoBackupOriginalGroupTests {
    @Test func stillPresentedPairPersistsItsOriginalMotionAndCannotDowngradeOnResume() throws {
        let source = PhotoBackupSource(localID: "synthetic-still", modifiedAt: Date(timeIntervalSince1970: 100), kind: .photo)
        var job = PhotoBackupJob(source: source)
        try job.begin(); try job.exported(hasOriginalPairedVideo: true)
        let motion = UUID()
        try job.recordMotion(motion)
        job.pause()
        var cold = try JSONDecoder().decode(PhotoBackupJob.self, from: JSONEncoder().encode(job))
        try cold.validate()
        #expect(cold.source == source && cold.id == job.id && cold.motionAssetID == motion && cold.requiresMotion)
        cold.queueForVerification(); try cold.begin()
        #expect(throws: PhotoBackupStateError.self) { try cold.exported() }
        try cold.exported(hasOriginalPairedVideo: true)
        #expect(cold.stage == .uploadingMotion && cold.source.kind == .photo)
    }

    @Test func rawUnknownDimensionsRemainUnknownAndBothReceiptsAreRequired() throws {
        let pair = try Self.pair()
        #expect(pair.raw.pixelWidth == 0 && pair.raw.pixelHeight == 0)
        let source = PhotoBackupSource(localID: "synthetic-raw-pair", modifiedAt: Date(timeIntervalSince1970: 100), kind: .photo)
        var job = PhotoBackupJob(source: source)
        try job.begin(); try job.exported(originalImagePair: pair)
        try job.recordImage(.init(assetID: UUID(), checksum: Data(repeating: 1, count: 20).base64EncodedString(), duplicate: true), role: .raw)
        #expect(throws: PhotoBackupStateError.self) { try job.imagesUploaded() }
        try job.recordImage(.init(assetID: UUID(), checksum: Data(repeating: 2, count: 20).base64EncodedString(), duplicate: false), role: .jpeg)
        try job.imagesUploaded(); try job.confirmVerifiedImages()
        let cold = try JSONDecoder().decode(PhotoBackupJob.self, from: JSONEncoder().encode(job))
        try cold.validate()
        #expect(cold.requiresImagePair && cold.source == source && cold.primaryAssetID == nil)
        #expect(cold.completedPhysicalSource?.kind == .rawJPEG && cold.imagePair == pair)
    }

    @Test func ordinaryLegacyJobHasNoImplicitAdditionalOriginals() throws {
        let source = PhotoBackupSource(localID: "synthetic-legacy", modifiedAt: Date(timeIntervalSince1970: 100), kind: .photo)
        let job = PhotoBackupJob(source: source)
        let cold = try JSONDecoder().decode(PhotoBackupJob.self, from: JSONEncoder().encode(job))
        #expect(!cold.requiresMotion && !cold.requiresImagePair && cold.hasOriginalPairedVideo == nil && cold.originalImagePair == nil)
    }

    @Test func interruptedNativeContinuationRetainsReceiptsAndRequiresSavedConsent() throws {
        let source = PhotoBackupSource(localID: "synthetic-interrupted", modifiedAt: Date(timeIntervalSince1970: 100), kind: .livePhoto)
        var journal = PhotoBackupJournal(namespace: "synthetic-namespace")
        try journal.applyLibraryScan(.plan([.init(source: source, capturedAt: nil)]), allowCloud: true)
        try journal.setNativeForegroundBackupEnabled(true)
        let id = try #require(journal.jobs.first?.id), motion = UUID()
        try journal.update(id) { job in
            try job.begin(); try job.exported(); try job.recordMotion(motion); job.pause()
        }
        #expect(try journal.resumeInterruptedNativeWork([source]) == [id])
        #expect(journal.jobs.first?.motionAssetID == motion && journal.jobs.first?.attempts == 1 && journal.jobs.first?.stage == .queued)
        try journal.update(id) { job in job.pause() }
        #expect(journal.jobs.first?.failure == .interrupted)
        #expect(try journal.resumeInterruptedNativeWork([source]) == [id])
        try journal.update(id) { job in try job.begin(); job.pause() }
        try journal.setNativeForegroundBackupEnabled(false)
        #expect(throws: PhotoBackupStateError.self) { try journal.resumeInterruptedNativeWork([source]) }
        #expect(journal.jobs.first?.stage == .paused && journal.jobs.first?.motionAssetID == motion)
    }

    @Test func completedRecoveredPairDoesNotCreateANewTaskAfterClassifierUpgrade() throws {
        let source = PhotoBackupSource(localID: "synthetic-upgrade", modifiedAt: Date(timeIntervalSince1970: 100), kind: .photo)
        let pair = try Self.pair()
        var journal = PhotoBackupJournal(namespace: "synthetic-namespace")
        try journal.applyLibraryScan(.plan([.init(source: source, capturedAt: nil)]), allowCloud: true)
        try journal.setNativeForegroundBackupEnabled(true)
        let id = try #require(journal.jobs.first?.id)
        try journal.update(id) { job in
            try job.begin(); try job.exported(originalImagePair: pair)
            try job.recordImage(.init(assetID: UUID(), checksum: Data(repeating: 1, count: 20).base64EncodedString(), duplicate: true), role: .raw)
            try job.recordImage(.init(assetID: UUID(), checksum: Data(repeating: 2, count: 20).base64EncodedString(), duplicate: true), role: .jpeg)
            try job.imagesUploaded(); try job.confirmVerifiedImages()
        }
        let classified = PhotoBackupSource(localID: source.localID, modifiedAt: source.modifiedAt, kind: .rawJPEG, rawJPEG: pair)
        #expect(try journal.applyNativeAutomaticLibraryScan(.plan([.init(source: classified, capturedAt: nil)])) == 0)
        #expect(journal.jobs.count == 1 && journal.jobs.first?.id == id)
    }

    private static func pair() throws -> PhotoBackupRawJPEGSource {
        try .init(originals: [
            .init(kind: .alternatePhoto, uniformTypeIdentifier: "com.adobe.raw-image", originalFilename: "synthetic.dng", pixelWidth: 0, pixelHeight: 0),
            .init(kind: .photo, uniformTypeIdentifier: "public.jpeg", originalFilename: "synthetic.jpg", pixelWidth: 64, pixelHeight: 64),
        ], hasAdjustments: false, adjustmentTime: nil)
    }
}
