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
}
