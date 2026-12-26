import GRDB
import XCTest
@testable import BiscuitTin

final class EarlierSignInTests: XCTestCase {
    private var fixture: RemoteFixture!

    override func setUp() async throws { fixture = try RemoteFixture() }
    override func tearDown() { fixture.tearDown() }

    private func finish(_ state: String, signInID: String?) async throws -> (state: String?, links: Int) {
        try await fixture.database.writer().write { db in
            try db.execute(sql: "DELETE FROM backup_state")
            try db.execute(sql: "INSERT INTO backup_state (local_identifier, checksum_hex, state, updated_at) VALUES ('L1', 'aa', ?, 0)",
                           arguments: [state])
        }
        let ticket = BackgroundUploader.Ticket(localIdentifier: "L1", checksumHex: "aa", filename: "IMG.JPG", byteCount: 1,
                                               bodyFilename: "x", modifiedBeforeExport: nil, signInID: signInID)
        let response = try JSONDecoder().decode(Immich.UploadResponse.self, from: Data(#"{"id":"R1","status":"created"}"#.utf8))
        await fixture.makeEngine().record(.init(ticket: ticket, result: .success(response)))
        let links = try await fixture.database.writer().read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM facet_links WHERE immich_id IS NOT NULL") ?? 0
        }
        return (try await fixture.backupState("L1")?.state, links)
    }

    func testAnUploadFromAnEarlierSignInIsNotABackup() async throws {
        let waiting = try await finish("uploading", signInID: "earlier")
        XCTAssertEqual(waiting.state, "pending")
        XCTAssertEqual(waiting.links, 0)
    }

    /// The new account's scope can have excluded the photo by then.
    func testItLeavesANewerDecisionAlone() async throws {
        let excluded = try await finish("out_of_scope", signInID: "earlier")
        XCTAssertEqual(excluded.state, "out_of_scope")
        XCTAssertEqual(excluded.links, 0)
    }

    func testAnUploadOfThisSignInIs() async throws {
        let done = try await finish("uploading", signInID: nil)
        XCTAssertEqual(done.state, "uploaded")
        XCTAssertEqual(done.links, 1)
    }
}
