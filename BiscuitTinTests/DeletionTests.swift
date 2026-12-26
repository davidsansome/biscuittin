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
