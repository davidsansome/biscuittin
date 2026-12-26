import UniformTypeIdentifiers
import XCTest
@testable import BiscuitTin

final class OverlappingEditTests: XCTestCase {
    private var fixture: RemoteFixture!

    override func setUp() async throws { fixture = try RemoteFixture() }
    override func tearDown() { fixture.tearDown() }

    private func seedPhoto(_ id: String = "orig") async throws {
        let url = try LivePhotoFixture.makeStill(type: .jpeg, identifier: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        try await fixture.seed(id, checksum: "aa", file: try Data(contentsOf: url))
    }

    private func orientation(_ id: String) throws -> CGSize {
        let image = try XCTUnwrap(UIImage(data: try XCTUnwrap(fixture.server.asset(id)).file))
        return image.size
    }

    func testOverlappingRotationsBothApply() async throws {
        try await seedPhoto()
        let before = try orientation("orig")
        XCTAssertNotEqual(before.width, before.height)
        fixture.server.uploadDelay = 0.3
        let service = fixture.service
        async let first: Void = service.rotateRemote(immichID: "orig", clockwise: true, rotator: ImageRotator())
        try await fixture.server.waitForUploads(1)
        async let second: Void = service.rotateRemote(immichID: "orig", clockwise: true, rotator: ImageRotator())
        _ = try await (first, second)

        XCTAssertEqual(fixture.server.live.count, 1)
        let result = try XCTUnwrap(fixture.server.live.first)
        XCTAssertEqual(try orientation(result), before, "two quarter turns are a half turn")
        let current = try await service.currentID(for: "orig")
        XCTAssertEqual(current, result)
        XCTAssertNotEqual(result, "orig")
        XCTAssertEqual(fixture.server.uploadsStarted, 2)
    }

    func testQueuedRotationIsAppliedWithTheNextOne() async throws {
        try await seedPhoto()
        let before = try orientation("orig")
        let service = fixture.service
        try await service.enqueuePendingRotation(localIdentifier: nil, immichID: "orig", mediaKind: .image, clockwise: true)
        try await service.rotateRemote(immichID: "orig", clockwise: true, rotator: ImageRotator())
        await service.retryPendingEdits()

        XCTAssertEqual(fixture.server.uploadsStarted, 1)
        XCTAssertEqual(fixture.server.live.count, 1)
        XCTAssertEqual(try orientation(try XCTUnwrap(fixture.server.live.first)), before)
    }

    /// The viewer holds the id the photo had when it was opened.
    func testAnActionOnTheOldIDReachesTheReplacement() async throws {
        try await seedPhoto()
        // Left over from the copy Free Up Space deleted.
        try await fixture.database.writer().write { db in
            try db.execute(sql: "UPDATE facet_links SET local_identifier = 'Gone' WHERE immich_id = 'orig'")
        }
        let store = await fixture.makeStore()
        await store.refresh()
        let actions = await fixture.makeActions(store)
        let id = AssetID.remote("orig")

        for _ in 0..<2 {
            let outcome = await actions.rotate(ids: [id], clockwise: true)
            XCTAssertNil(outcome.firstError)
        }
        XCTAssertEqual(fixture.server.live.count, 1)
        let plan = await actions.deletePlan(ids: [id])
        XCTAssertEqual(plan.remoteOnly, [id])
        // What the viewer holds once it has taken on the new id, before the timeline hears of it.
        let current = await store.fullyResolvedAsset(for: id)?.id
        XCTAssertNotEqual(current, id)
        let adopted = await store.fullyResolvedAsset(for: try XCTUnwrap(current))
        XCTAssertEqual(adopted?.id, current)
        let outcome = await actions.delete(ids: [id])
        XCTAssertNil(outcome.firstError)
        XCTAssertEqual(fixture.server.live, [])
    }

    func testRetryAloneAppliesTheQueuedRotationOnce() async throws {
        try await seedPhoto()
        let before = try orientation("orig")
        let service = fixture.service
        try await service.enqueuePendingRotation(localIdentifier: nil, immichID: "orig", mediaKind: .image, clockwise: true)
        await service.retryPendingEdits()
        await service.retryPendingEdits()

        XCTAssertEqual(fixture.server.uploadsStarted, 1)
        let after = try orientation(try XCTUnwrap(fixture.server.live.first))
        XCTAssertEqual(after, CGSize(width: before.height, height: before.width))
    }

    /// The upload landed but retiring the old asset failed; the next rotation must build on it.
    func testUnfinishedReplacementIsFinishedBeforeTheNextRotation() async throws {
        try await seedPhoto()
        let before = try orientation("orig")
        let service = fixture.service
        fixture.server.failNext("DELETE", "/api/assets", status: 500)
        do {
            try await service.rotateRemote(immichID: "orig", clockwise: true, rotator: ImageRotator())
            XCTFail("the old asset could not be retired")
        } catch is ReplacementIncomplete {}
        try await service.rotateRemote(immichID: "orig", clockwise: true, rotator: ImageRotator())
        await service.retryPendingEdits()

        XCTAssertEqual(fixture.server.live.count, 1)
        XCTAssertEqual(try orientation(try XCTUnwrap(fixture.server.live.first)), before)
    }

    func testAnEditCarriesTheAlbumsOver() async throws {
        try await seedPhoto()
        try await fixture.service.rotateRemote(immichID: "orig", clockwise: true, rotator: ImageRotator())
        XCTAssertEqual(fixture.server.detailCopies, [["orig", try XCTUnwrap(fixture.server.live.first)]])
    }

    func testAKeyThatMayNotCopyDetailsCanStillEdit() async throws {
        try await seedPhoto()
        fixture.server.failNext("PUT", "/api/assets/copy", status: 403)
        try await fixture.service.rotateRemote(immichID: "orig", clockwise: true, rotator: ImageRotator())
        XCTAssertEqual(fixture.server.live.count, 1)
        XCTAssertNotEqual(fixture.server.live, ["orig"])
    }

    func testAlbumsThatCouldNotBeCopiedYetKeepTheOriginal() async throws {
        try await seedPhoto()
        let service = fixture.service
        fixture.server.failNext("PUT", "/api/assets/copy", status: 503)
        try? await service.rotateRemote(immichID: "orig", clockwise: true, rotator: ImageRotator())
        XCTAssertEqual(fixture.server.live.count, 2)
        XCTAssertTrue(fixture.server.live.contains("orig"))
        await service.retryPendingEdits()
        XCTAssertEqual(fixture.server.detailCopies.map(\.first), ["orig"])
        XCTAssertEqual(fixture.server.live.count, 1)
        XCTAssertFalse(fixture.server.live.contains("orig"))
    }

    func testAnEditTheServerFailsOnDoesNotBlockTheRest() async throws {
        try await seedPhoto("a")
        try await fixture.database.writer().write { db in try db.execute(sql: "DELETE FROM facet_links") }
        try await seedPhoto("b")
        let service = fixture.service
        for id in ["a", "b"] {
            try await service.enqueuePendingRotation(localIdentifier: nil, immichID: id, mediaKind: .image, clockwise: true)
        }
        fixture.server.failNext("GET", "/api/assets/a/original", status: 502)
        await service.retryPendingEdits()
        let waiting = try await service.queuedEdit(immichID: "a")
        XCTAssertEqual(waiting?.retryCount, 1)
        let done = try await service.queuedEdit(immichID: "b")
        XCTAssertNil(done)
        XCTAssertEqual(fixture.server.uploadsStarted, 1)
    }

    func testThreeServerErrorsInARowStopTheRetry() async throws {
        let service = fixture.service
        for id in ["a", "b", "c", "d"] {
            try await fixture.seed(id, checksum: "sha-\(id)")
            try await service.enqueuePendingRotation(localIdentifier: nil, immichID: id, mediaKind: .image, clockwise: true)
            fixture.server.failNext("GET", "/api/assets/\(id)/original", status: 503)
        }
        await service.retryPendingEdits()
        var retries = [Int]()
        for id in ["a", "b", "c", "d"] { retries.append(try await service.queuedEdit(immichID: id)?.retryCount ?? -1) }
        XCTAssertEqual(retries, [1, 1, 1, 0])
    }

    /// The asset left behind is the first rotation's result, not the one the caller knew.
    func testARetryRetiresTheAssetThatWasActuallyReplaced() async throws {
        try await seedPhoto()
        let before = try orientation("orig")
        let service = fixture.service
        try await service.rotateRemote(immichID: "orig", clockwise: true, rotator: ImageRotator())
        for path in ["/api/assets", "/api/assets"] { fixture.server.failNext("DELETE", path, status: 500) }
        for _ in 0..<2 {
            do {
                try await service.rotateRemote(immichID: "orig", clockwise: true, rotator: ImageRotator())
                XCTFail("nothing could be retired")
            } catch {}
        }
        // Three turns were asked for: one done, one uploaded, one only queued.
        await service.retryPendingEdits()
        XCTAssertEqual(fixture.server.live.count, 1)
        let after = try orientation(try XCTUnwrap(fixture.server.live.first))
        XCTAssertEqual(after, CGSize(width: before.height, height: before.width))
        let left = try await service.queuedEdit(immichID: service.currentID(for: "orig"))
        XCTAssertNil(left)
    }
}
