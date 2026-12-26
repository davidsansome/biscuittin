import GRDB
import XCTest
@testable import BiscuitTin

/// Free Up Space must never delete the only copy of anything (D18).
final class FreeUpSpaceTests: XCTestCase {
    private var databaseURL: URL!
    private var database: AppDatabase!
    private var service: RemoteLibraryService!

    override func setUpWithError() throws {
        databaseURL = FileManager.default.temporaryDirectory.appendingPathComponent("free-\(UUID()).sqlite")
        database = AppDatabase(fileURL: databaseURL)
        service = RemoteLibraryService(
            database: database,
            session: ImmichAuthSession(defaults: UserDefaults(suiteName: "free-\(UUID())")!),
            resolver: PHAssetResolver(), exporter: LocalAssetExporter())
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: databaseURL)
    }

    private func seedBackedUp(_ local: String, modifiedAt: Double? = 100) async throws {
        var record = RemoteAssetRecord(placeholderID: "r-\(local)")
        record.checksumHex = "sha-\(local)"
        let seeded = record
        try await database.writer().write { db in
            try seeded.insert(db)
            try db.execute(sql: "INSERT INTO facet_links (checksum_hex, local_identifier, immich_id) VALUES (?, ?, ?)",
                           arguments: [seeded.checksumHex, local, seeded.immichID])
            try BackupStateRecord(localIdentifier: local, checksumHex: seeded.checksumHex, state: .uploaded).insert(db)
            try db.execute(sql: "UPDATE backup_state SET modified_at = ? WHERE local_identifier = ?",
                           arguments: [modifiedAt, local])
        }
    }

    // MARK: - Unsent edits

    func testPhotoWithAQueuedEditIsKept() async throws {
        try await seedBackedUp("Edited")
        try await seedBackedUp("Untouched")
        try await service.enqueueLocalReconcile(localIdentifier: "Edited", immichID: "r-Edited", mediaKind: .image)
        let deletable = try await service.locallyDeletable()
        XCTAssertEqual(deletable, ["Untouched": Date(timeIntervalSince1970: 100)])
    }

    func testPhotoWithAnEditBeingSentIsKept() async throws {
        try await seedBackedUp("Edited")
        try await seedBackedUp("Untouched")
        await service.setActivePushes(["Edited": 1])
        let deletable = try await service.locallyDeletable()
        XCTAssertEqual(Array(deletable.keys), ["Untouched"])
    }

    func testPhotoWithNoRecordedModificationDateIsKept() async throws {
        try await seedBackedUp("Unknown", modifiedAt: nil)
        let deletable = try await service.locallyDeletable()
        XCTAssertTrue(deletable.isEmpty)
    }

    func testPhotoModifiedSinceItsBackupIsNotUnchanged() {
        let backedUp = Date(timeIntervalSince1970: 100)
        XCTAssertTrue(FreeUpSpacePlan.isUnchanged(modified: backedUp, sinceBackup: backedUp))
        XCTAssertFalse(FreeUpSpacePlan.isUnchanged(modified: backedUp.addingTimeInterval(5), sinceBackup: backedUp))
        XCTAssertFalse(FreeUpSpacePlan.isUnchanged(modified: nil, sinceBackup: backedUp))
    }
}

// MARK: - Confirming with the server

final class FreeUpSpaceConfirmationTests: XCTestCase {
    private var fixture: RemoteFixture!

    override func setUp() async throws { fixture = try RemoteFixture() }
    override func tearDown() { fixture.tearDown() }

    func testOnlyPhotosTheServerStillHasAreConfirmed() async throws {
        for name in ["Kept", "Trashed", "Gone"] {
            try await fixture.seed("r-\(name)", checksum: "sha-\(name)", local: name)
        }
        fixture.server.trash("r-Trashed")
        fixture.server.purge("r-Gone")
        let confirmed = try await fixture.service.confirmedOnServer(["Kept", "Trashed", "Gone"], livePhotos: [])
        XCTAssertEqual(confirmed, ["Kept"])
    }

    func testLivePhotoNeedsItsVideoOnTheServer() async throws {
        try await fixture.seed("r1", checksum: "s1", local: "StillOnly")
        try await fixture.seed("r2", checksum: "s2", local: "Paired")
        try await fixture.seed("r3", checksum: "s3", local: "VideoInTrash")
        for (still, motion) in [("r2", "m2"), ("r3", "m3")] {
            fixture.server.add(motion, .init(checksum: motion))
            fixture.server.setMotion(motion, of: still)
        }
        fixture.server.trash("m3")
        let all = ["StillOnly", "Paired", "VideoInTrash"]
        let confirmed = try await fixture.service.confirmedOnServer(all, livePhotos: Set(all))
        XCTAssertEqual(confirmed, ["Paired"])
        let withMotion = try await fixture.service.localIdentifiersWithServerMotion()
        XCTAssertFalse(withMotion.contains("VideoInTrash"))
    }

    /// A link to a version from before an edit must not vouch for the current one.
    func testAnOldLinkDoesNotCount() async throws {
        try await fixture.seed("r-new", checksum: "new", local: "L1")
        fixture.server.add("r-old", .init(checksum: "old"))
        fixture.server.purge("r-new")
        try await fixture.database.writer().write { db in
            try db.execute(sql: "INSERT INTO facet_links (checksum_hex, local_identifier, immich_id) VALUES ('old', 'L1', 'r-old')")
        }
        let confirmed = try await fixture.service.confirmedOnServer(["L1"], livePhotos: [])
        XCTAssertEqual(confirmed, [])
    }

    func testNothingIsConfirmedOffline() async throws {
        try await fixture.seed("r1", checksum: "s1", local: "L1")
        fixture.server.isOffline = true
        do {
            _ = try await fixture.service.confirmedOnServer(["L1"], livePhotos: [])
            XCTFail("an unreachable server must not confirm anything")
        } catch {}
    }
}

// MARK: - Files backup never sends

final class FilesLeftBehindTests: XCTestCase {
    func testEverythingSentCanGo() {
        XCTAssertFalse(LocalAssetExporter.hasFilesBackupLeavesBehind([.photo], kind: .image))
        XCTAssertFalse(LocalAssetExporter.hasFilesBackupLeavesBehind([.photo, .pairedVideo], kind: .livePhoto))
        XCTAssertFalse(LocalAssetExporter.hasFilesBackupLeavesBehind([.video], kind: .video))
        XCTAssertFalse(LocalAssetExporter.hasFilesBackupLeavesBehind([.alternatePhoto], kind: .image),
                       "a photo that is only RAW is sent as RAW")
    }

    func testRawPlusJPEGIsKept() {
        XCTAssertTrue(LocalAssetExporter.hasFilesBackupLeavesBehind([.photo, .alternatePhoto], kind: .image))
    }

    func testVideoOfAPhotoWithLiveTurnedOffIsKept() {
        XCTAssertTrue(LocalAssetExporter.hasFilesBackupLeavesBehind([.photo, .pairedVideo], kind: .image))
    }

    func testUnknownContentsAreKept() {
        XCTAssertTrue(LocalAssetExporter.hasFilesBackupLeavesBehind([], kind: .image))
    }

    func testSlowMotionSettingsAreKept() {
        XCTAssertTrue(LocalAssetExporter.hasFilesBackupLeavesBehind([.video, .adjustmentData], kind: .video))
    }

    func testOriginalBehindAnEditIsKept() {
        XCTAssertTrue(LocalAssetExporter.hasFilesBackupLeavesBehind(
            [.photo, .adjustmentData, .fullSizePhoto], kind: .image))
        XCTAssertTrue(LocalAssetExporter.hasFilesBackupLeavesBehind(
            [.video, .adjustmentData, .fullSizeVideo], kind: .video))
        XCTAssertTrue(LocalAssetExporter.hasFilesBackupLeavesBehind(
            [.photo, .fullSizePhoto, .pairedVideo, .fullSizePairedVideo], kind: .livePhoto))
    }
}

private extension RemoteLibraryService {
    func setActivePushes(_ pushes: [String: Int]) { activePushes = pushes }
}
