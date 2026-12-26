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

private extension RemoteLibraryService {
    func setActivePushes(_ pushes: [String: Int]) { activePushes = pushes }
}
