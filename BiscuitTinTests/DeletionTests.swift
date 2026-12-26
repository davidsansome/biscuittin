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
