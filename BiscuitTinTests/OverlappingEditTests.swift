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
