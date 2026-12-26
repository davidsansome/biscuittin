import ImageIO
import Photos
import UniformTypeIdentifiers
import XCTest
@testable import BiscuitTin

final class AnimatedRotationTests: XCTestCase {
    /// Three 40x20 frames, red on the left half, shown for 0.3 s each, repeating five times.
    private func makeGIF() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("animated-\(UUID().uuidString).gif")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.gif.identifier as CFString, 3, nil))
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 5]] as CFDictionary)
        for blue in [0.0, 0.5, 1.0] {
            let context = try XCTUnwrap(CGContext(data: nil, width: 40, height: 20, bitsPerComponent: 8, bytesPerRow: 0,
                                                  space: CGColorSpaceCreateDeviceRGB(),
                                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            context.setFillColor(red: 0, green: 0, blue: blue, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 40, height: 20))
            context.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 20, height: 20))
            CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()),
                                       [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.3]] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func pixel(_ image: CGImage, x: Int, y: Int) throws -> [UInt8] {
        var pixel = [UInt8](repeating: 0, count: 4)
        let context = try XCTUnwrap(CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        // Coordinates from the top left.
        context.draw(image, in: CGRect(x: -x, y: y - image.height + 1, width: image.width, height: image.height))
        return pixel
    }

    func testEveryFrameIsRotated() async throws {
        let original = try makeGIF()
        defer { try? FileManager.default.removeItem(at: original) }
        let rotated = try await ImageRotator().rotateRemoteOriginal(fileURL: original, clockwise: true)
        defer { try? FileManager.default.removeItem(at: rotated) }

        let source = try XCTUnwrap(CGImageSourceCreateWithURL(rotated as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.gif.identifier)
        XCTAssertEqual(CGImageSourceGetCount(source), 3)
        let file = try XCTUnwrap(CGImageSourceCopyProperties(source, nil) as? [CFString: Any])
        XCTAssertEqual((file[kCGImagePropertyGIFDictionary] as? [CFString: Any])?[kCGImagePropertyGIFLoopCount] as? Int, 5)
        for index in 0..<3 {
            let frame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, index, nil))
            XCTAssertEqual([frame.width, frame.height], [20, 40])
            // Turned clockwise, the left half is the top.
            XCTAssertGreaterThan(try pixel(frame, x: 10, y: 5)[0], 200)
            let below = try pixel(frame, x: 10, y: 35)
            XCTAssertLessThan(below[0], 60)
            XCTAssertEqual(Double(below[2]), [0, 128, 255][index], accuracy: 40, "frame \(index)")
            let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            let delay = (properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any])?[kCGImagePropertyGIFDelayTime] as? Double
            XCTAssertEqual(try XCTUnwrap(delay), 0.3, accuracy: 0.01)
        }
    }

    func testAFormatWithoutAnimationIsRefused() throws {
        let original = try makeGIF()
        defer { try? FileManager.default.removeItem(at: original) }
        XCTAssertThrowsError(try ImageRotator().rotate(fileURL: original, clockwise: true,
                                                       preferredUTI: UTType.jpeg.identifier)) {
            guard case RotationError.animationWouldBeLost = $0 else { return XCTFail("\($0)") }
        }
    }

    /// The second rotation of a photo goes through its saved edit instead.
    func testASavedRotationKeepsTheFrames() throws {
        let original = try makeGIF()
        defer { try? FileManager.default.removeItem(at: original) }
        let written = try EditRenderer.write(EditRecipe(quarterTurns: 2), source: original, type: .gif, keepsIdentity: true)
        defer { try? FileManager.default.removeItem(at: written) }
        let source = try XCTUnwrap(CGImageSourceCreateWithURL(written as CFURL, nil))
        XCTAssertEqual(CGImageSourceGetCount(source), 3)
        // Upside down, the red half is on the right.
        let frame = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        XCTAssertGreaterThan(try pixel(frame, x: 35, y: 10)[0], 200)
    }

    func testARefusedRotationIsNotRetried() async throws {
        let fixture = try RemoteFixture()
        defer { fixture.tearDown() }
        struct Refusing: AssetRotator {
            let supportedKind = MediaKind.image
            func rotateLocal(input: PHContentEditingInput, clockwise: Bool, outputType: UTType) async throws -> URL {
                throw RotationError.animationWouldBeLost
            }
            func rotateRemoteOriginal(fileURL: URL, clockwise: Bool) async throws -> URL {
                throw RotationError.animationWouldBeLost
            }
        }
        try await fixture.seed("a", checksum: "aa")
        try await fixture.service.enqueuePendingRotation(localIdentifier: nil, immichID: "a", mediaKind: .image, clockwise: true)
        do {
            try await fixture.service.rotateRemote(immichID: "a", clockwise: true, rotator: Refusing())
            XCTFail("not refused")
        } catch RotationError.animationWouldBeLost {}
        let queued = try await fixture.service.queuedEdit(immichID: "a")
        XCTAssertNil(queued)
    }
}
