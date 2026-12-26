import GRDB
import UniformTypeIdentifiers
import XCTest
@testable import BiscuitTin

final class FullSyncTests: XCTestCase {
    private var fixture: RemoteFixture!

    override func setUp() async throws { fixture = try RemoteFixture() }
    override func tearDown() { fixture.tearDown() }

    /// Runs `work` while the server is preparing a full sync, which mentions only `lines`.
    private func duringAFullSync(mentioning lines: [String] = [], _ work: () async throws -> Void) async throws {
        fixture.server.syncLines = lines + [FakeImmichServer.syncComplete]
        fixture.server.syncDelay = 0.5
        let service = fixture.service, client = fixture.client
        let sync = Task { _ = try await service.syncStream(client: client, reset: true, isSignedIn: { true }) }
        try await fixture.server.waitForSyncs(1)
        try await work()
        try await sync.value
    }

    private func upload(_ identifier: String, id: String) async throws {
        try await fixture.database.writer().write { db in
            try BackupStateRecord(localIdentifier: identifier, checksumHex: "sha-\(id)", state: .uploading).insert(db)
        }
        fixture.server.add(id, .init(checksum: "sha-\(id)"))
        let ticket = BackgroundUploader.Ticket(localIdentifier: identifier, checksumHex: "sha-\(id)", filename: "IMG.JPG",
                                               byteCount: 1, bodyFilename: "x", modifiedBeforeExport: nil)
        await fixture.makeEngine().record(.init(ticket: ticket, result: .success(.init(id: id, status: "created"))))
    }

    func testAnUploadFinishedMeanwhileKeepsItsLink() async throws {
        try await upload("Before", id: "gone")
        try await Task.sleep(for: .milliseconds(20))
        try await duringAFullSync { try await self.upload("During", id: "new") }
        let copies = try await fixture.service.serverCopies(of: ["Before", "During"])
        XCTAssertEqual(copies, ["During": ["new"]], "the server no longer has the earlier one")
    }

    /// The upload turned out to be a copy in the server's trash, and took it out.
    func testACopyRestoredMeanwhileIsNotHiddenAgain() async throws {
        try await duringAFullSync(mentioning: [FakeImmichServer.trashedSyncLine("old", checksumHex: "sha-old")]) {
            try await self.upload("During", id: "old")
        }
        let copies = try await fixture.service.serverCopies(of: ["During"])
        XCTAssertEqual(copies, ["During": ["old"]])
    }

    func testAnEditFinishedMeanwhileKeepsItsResult() async throws {
        let url = try LivePhotoFixture.makeStill(type: .jpeg, identifier: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try await fixture.seed("a", checksum: "aa", file: try Data(contentsOf: url))
        try await fixture.seed("gone", checksum: "bb")
        let service = fixture.service
        // As a server that read its database just before the edit.
        try await duringAFullSync(mentioning: [FakeImmichServer.syncLine("a", checksumHex: "aa")]) {
            try await service.rotateRemote(immichID: "a", clockwise: true, rotator: ImageRotator())
        }
        let result = try await service.currentID(for: "a")
        let cached = try await fixture.cached()
        XCTAssertEqual(cached, [result])
    }
}
