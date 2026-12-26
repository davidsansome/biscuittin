import GRDB
import UniformTypeIdentifiers
import XCTest
@testable import BiscuitTin

/// Two photos with the same bytes have one copy on the server between them.
final class IdenticalPhotoTests: XCTestCase {
    private var fixture: RemoteFixture!

    override func setUp() async throws {
        fixture = try RemoteFixture()
        let url = try LivePhotoFixture.makeStill(type: .jpeg, identifier: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try await fixture.seed("shared", checksum: "aa", local: "One", file: try Data(contentsOf: url))
        try await fixture.database.writer().write { db in
            try BackupStateRecord(localIdentifier: "Two", checksumHex: "aa", state: .uploaded).insert(db)
        }
    }
    override func tearDown() { fixture.tearDown() }

    private func delete(_ identifier: String) async throws {
        let store = await fixture.makeStore()
        await store.applyChange(.insert([AssetStub(id: .local(identifier), captureDate: Date(), hasLocal: true, hasRemote: true,
                                                   kind: .image, durationSeconds: 0, pixelWidth: 100, pixelHeight: 100,
                                                   latitude: .nan, longitude: .nan)]))
        let outcome = await fixture.makeActions(store).delete(ids: [.local(identifier)])
        XCTAssertNil(outcome.firstError)
    }

    func testDeletingOneKeepsTheCopyForTheOther() async throws {
        fixture.photosHere = ["One", "Two"]
        try await delete("One")
        XCTAssertEqual(fixture.server.live, ["shared"])
        let copies = try await fixture.service.serverCopies(of: ["One", "Two"])
        XCTAssertEqual(copies, ["Two": ["shared"]])

        fixture.photosHere = ["Two"]
        try await delete("Two")
        XCTAssertEqual(fixture.server.live, [], "nothing needs it any more")
    }

    func testAPhotoNoLongerInTheLibraryDoesNotKeepTheCopy() async throws {
        fixture.photosHere = ["One"]
        try await delete("One")
        XCTAssertEqual(fixture.server.live, [])
    }

    private func editOne() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("edited-\(UUID().uuidString).jpg")
        try Data([0xFF, 0xD8, 0xFF, 1, 2, 0xFF, 0xD9]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let found = try await fixture.service.record(for: "shared")
        try await fixture.service.replaceRemoteFile(oldID: "shared", fileURL: file, exportedFilename: "IMG_1.JPG",
                                                    record: try XCTUnwrap(found), localIdentifier: "One",
                                                    localModifiedAt: Date(), width: 10, height: 10, motion: .none)
    }

    /// The shared copy must stay for the other photo, but the edited one must not.
    func testDeletingOneWhileItsEditIsSent() async throws {
        fixture.photosHere = ["One", "Two"]
        fixture.server.uploadDelay = 0.4
        let edit = Task { try await self.editOne() }
        try await fixture.server.waitForUploads(1)
        fixture.photosHere = ["Two"]
        try await delete("One")
        try await edit.value
        XCTAssertEqual(fixture.server.live, ["shared"])
        let copies = try await fixture.service.serverCopies(of: ["One", "Two"])
        XCTAssertEqual(copies, ["Two": ["shared"]])
    }

    /// Backup can link the copy to the other photo while the edit is on its way.
    func testEditingOneThatLostTheLinkLeavesTheOriginal() async throws {
        fixture.photosHere = ["One", "Two"]
        try await fixture.database.writer().write { db in
            try db.execute(sql: "UPDATE facet_links SET local_identifier = 'Two' WHERE immich_id = 'shared'")
        }
        try await editOne()
        XCTAssertTrue(fixture.server.live.contains("shared"))
    }

    func testEditingOneLeavesTheOriginalForTheOther() async throws {
        fixture.photosHere = ["One", "Two"]
        try await editOne()
        XCTAssertEqual(fixture.server.live.count, 2)
        let copies = try await fixture.service.serverCopies(of: ["One", "Two"])
        XCTAssertEqual(copies["Two"], ["shared"])
        XCTAssertEqual(copies["One"]?.count, 1)
        XCTAssertNotEqual(copies["One"], ["shared"])
    }
}
