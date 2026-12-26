import GRDB
import XCTest
@testable import BiscuitTin

final class DeletionTests: XCTestCase {
    private var fixture: RemoteFixture!

    override func setUp() async throws { fixture = try RemoteFixture() }
    override func tearDown() { fixture.tearDown() }

    func testAnUnknownAssetDoesNotStopTheRest() async throws {
        for id in ["a", "b", "c", "d", "e"] { try await fixture.seed(id, checksum: "sha-\(id)") }
        fixture.server.purge("c")
        try await fixture.service.deleteRemote(ids: ["a", "b", "c", "d", "e"])
        XCTAssertEqual(fixture.server.live, [])
        XCTAssertEqual(fixture.server.trashed, ["a", "b", "d", "e"])
        let cached = try await fixture.cached()
        XCTAssertEqual(cached, [])
    }

    private func visible() async throws -> [String] {
        try await fixture.service.remoteStubs().compactMap(\.id.immichID).sorted()
    }

    func testOfflineDeleteIsHiddenAtOnceAndSentLater() async throws {
        try await fixture.seed("a", checksum: "aa")
        try await fixture.seed("b", checksum: "bb")
        let store = await fixture.makeStore()
        await store.refresh()
        fixture.server.isOffline = true
        let outcome = await fixture.makeActions(store).delete(ids: [.remote("a")])
        XCTAssertNil(outcome.firstError)
        await store.refresh()
        let shown = await store.currentSnapshot().buckets.flatMap(\.items).map(\.id).filter { $0.localIdentifier == nil }
        XCTAssertEqual(shown, [.remote("b")])
        XCTAssertEqual(fixture.server.live, ["a", "b"])

        await fixture.service.retryPendingEdits()
        XCTAssertEqual(fixture.server.live, ["a", "b"], "still offline")
        fixture.server.isOffline = false
        await fixture.service.retryPendingEdits()
        XCTAssertEqual(fixture.server.live, ["b"])
        let ids = try await visible()
        XCTAssertEqual(ids, ["b"])
    }

    private func sync() async throws {
        let service = fixture.service, client = fixture.client
        _ = try await service.syncStream(client: client, reset: false, isSignedIn: { true })
    }

    func testASyncAnsweredBeforeTheDeleteDoesNotUndoIt() async throws {
        try await fixture.seed("a", checksum: "aa", local: "L1")
        fixture.server.syncLines = [FakeImmichServer.syncLine("a", checksumHex: "aa"), FakeImmichServer.syncComplete]
        fixture.server.syncDelay = 0.4
        let running = Task { try await self.sync() }
        try await fixture.server.waitForSyncs(1)
        try await fixture.service.deleteRemote(ids: ["a"])
        try await running.value
        let hidden = try await visible()
        XCTAssertEqual(hidden, [])
        let links = try await fixture.service.links()
        XCTAssertEqual(links, [:])

        // Restored on the server later.
        fixture.server.syncDelay = 0
        try await sync()
        let restored = try await visible()
        XCTAssertEqual(restored, ["a"])
    }

    /// The timeline has not heard of the upload yet, but the link is there.
    func testACopyUploadedMomentsAgoIsPartOfTheDelete() async throws {
        let store = await fixture.makeStore()
        await store.applyChange(.insert([AssetStub(id: .local("L1"), captureDate: Date(), hasLocal: true, hasRemote: false,
                                                   kind: .image, durationSeconds: 0, pixelWidth: 100, pixelHeight: 100,
                                                   latitude: .nan, longitude: .nan)]))
        try await fixture.seed("a", checksum: "aa", local: "L1")
        let plan = await fixture.makeActions(store).deletePlan(ids: [.local("L1")])
        XCTAssertEqual(plan.both, [.local("L1")])
        let copies = try await fixture.service.serverCopies(of: ["L1", "L2"])
        XCTAssertEqual(copies, ["L1": ["a"]])

        let outcome = await fixture.makeActions(store).delete(ids: [.local("L1")])
        XCTAssertNil(outcome.firstError)
        XCTAssertEqual(fixture.server.trashed, ["a"])
    }

    private func queueUpload(_ identifier: String, state: BackupStateRecord.State = .uploading) async throws {
        try await fixture.database.writer().write { db in
            try BackupStateRecord(localIdentifier: identifier, checksumHex: "up", state: state).insert(db)
        }
    }

    private func finishUpload(_ identifier: String, id: String, status: String = "created") async {
        fixture.server.add(id, .init(checksum: "up"))
        let ticket = BackgroundUploader.Ticket(localIdentifier: identifier, checksumHex: "up", filename: "IMG.JPG",
                                               byteCount: 1, bodyFilename: "x", modifiedBeforeExport: nil)
        await fixture.makeEngine().record(.init(ticket: ticket, result: .success(.init(id: id, status: status))))
    }

    func testAnUploadLandingAfterTheDeleteIsRemoved() async throws {
        try await queueUpload("L1")
        let copies = try await fixture.service.noteLocalDeletion(of: ["L1"])
        XCTAssertEqual(copies, [:])
        await finishUpload("L1", id: "late")
        XCTAssertEqual(fixture.server.live, [])
        let links = try await fixture.service.serverCopies(of: ["L1"])
        XCTAssertEqual(links, [:])
    }

    /// Control: the same upload is kept and linked when the photo was not deleted.
    func testAnOrdinaryUploadIsLinked() async throws {
        try await queueUpload("L1")
        await finishUpload("L1", id: "up1")
        XCTAssertEqual(fixture.server.live, ["up1"])
        let links = try await fixture.service.serverCopies(of: ["L1"])
        XCTAssertEqual(links, ["L1": ["up1"]])
    }

    /// The server already had that picture before this photo was sent.
    func testADuplicateIsNotDeletedWithThePhoto() async throws {
        try await queueUpload("L1")
        _ = try await fixture.service.noteLocalDeletion(of: ["L1"])
        await finishUpload("L1", id: "older", status: "duplicate")
        XCTAssertEqual(fixture.server.live, ["older"])
    }

    /// The scan read the library before the delete.
    func testAScanAlreadyUnderWayDoesNotQueueItAgain() async throws {
        try await queueUpload("L1")
        let startedAt = Date()
        _ = try await fixture.service.noteLocalDeletion(of: ["L1"])
        let row = BackupQueue.LibraryRow(identifier: "L1", created: Date(), modified: Date(), kind: .image)
        _ = try await fixture.database.writer().write { db in
            try BackupQueue.applyLibraryScan(db, rows: [row], anchor: nil, now: startedAt)
        }
        let state = try await fixture.backupState("L1")
        XCTAssertNil(state)
        await finishUpload("L1", id: "late")
        XCTAssertEqual(fixture.server.live, [])
    }

    func testAPhotoRecoveredFromRecentlyDeletedIsBackedUpAgain() async throws {
        try await queueUpload("L1")
        _ = try await fixture.service.noteLocalDeletion(of: ["L1"])
        let row = BackupQueue.LibraryRow(identifier: "L1", created: Date(), modified: Date(), kind: .image)
        _ = try await fixture.database.writer().write { db in
            try BackupQueue.applyLibraryScan(db, rows: [row], anchor: nil, now: Date().addingTimeInterval(1))
        }
        await finishUpload("L1", id: "again")
        XCTAssertEqual(fixture.server.live, ["again"])
        let state = try await fixture.backupState("L1")
        XCTAssertEqual(state?.state, "uploaded")
    }

    func testAQueuedRotationGoesWithThePhoto() async throws {
        try await fixture.seed("a", checksum: "aa")
        fixture.server.add("half-done", .init(checksum: "bb"))
        try await fixture.service.enqueuePendingRotation(localIdentifier: nil, immichID: "a", mediaKind: .image,
                                                         clockwise: true, uploadedID: "half-done", uploadedChecksum: "bb")
        try await fixture.service.deleteRemote(ids: ["a"])
        try await fixture.service.enqueuePendingRotation(localIdentifier: nil, immichID: "a", mediaKind: .image, clockwise: true)
        fixture.server.add("landed-late", .init(checksum: "cc"))
        try await fixture.service.enqueuePendingRotation(localIdentifier: nil, immichID: "a", mediaKind: .image,
                                                         clockwise: true, uploadedID: "landed-late", uploadedChecksum: "cc")
        await fixture.service.retryPendingEdits()
        XCTAssertEqual(fixture.server.live, [])
        XCTAssertEqual(fixture.server.uploadsStarted, 0)
    }

    func testDeletingDuringAnEditRemovesTheEditedCopy() async throws {
        let url = try LivePhotoFixture.makeStill(type: .jpeg, identifier: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try await fixture.seed("a", checksum: "aa", file: try Data(contentsOf: url))
        fixture.server.uploadDelay = 0.4
        let service = fixture.service
        let edit = Task { try await service.rotateRemote(immichID: "a", clockwise: true, rotator: ImageRotator()) }
        try await fixture.server.waitForUploads(1)
        try await service.deleteRemote(ids: ["a"])
        try await edit.value
        XCTAssertEqual(fixture.server.uploadsStarted, 1)
        XCTAssertEqual(fixture.server.live, [])
        let current = try await service.currentID(for: "a")
        XCTAssertEqual(current, "a", "the delete came too late to test anything")
        let ids = try await visible()
        XCTAssertEqual(ids, [])
    }

    /// Waiting cannot fix a refusal, so the photo must stay where the user can see it.
    func testRefusedDeleteIsReportedAndNotHidden() async throws {
        try await fixture.seed("a", checksum: "aa")
        fixture.server.failNext("DELETE", "/api/assets", status: 403)
        do {
            try await fixture.service.deleteRemote(ids: ["a"])
            XCTFail("the refusal must reach the user")
        } catch {}
        let ids = try await visible()
        XCTAssertEqual(ids, ["a"])
    }

    /// A proxy's 400, say. The photo is still there.
    func testAnyOtherRefusalIsNotADelete() async throws {
        try await fixture.seed("a", checksum: "aa")
        fixture.server.failNext("DELETE", "/api/assets", status: 400)
        do {
            try await fixture.service.deleteRemote(ids: ["a"])
            XCTFail("the refusal must reach the user")
        } catch {}
        let cached = try await fixture.cached()
        XCTAssertEqual(cached, ["a"])
    }
}
