import AVFoundation
import ImageIO
import Photos
import UniformTypeIdentifiers
import XCTest
@testable import BiscuitTin

/// Edits saved through the real photo library. Off by default, because they need access to it
/// and leave photos behind: iOS asks a person before anything can be deleted. Run in a simulator
/// that has photo access granted, with `TEST_RUNNER_PHOTO_LIBRARY_TESTS=1`.
final class PhotoLibraryEditTests: XCTestCase {
    private let editor = LocalAssetEditor()

    override func setUpWithError() throws {
        #if targetEnvironment(simulator)
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PHOTO_LIBRARY_TESTS"] == "1")
        try XCTSkipUnless(PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized)
        #else
        throw XCTSkip("never run against a person's own library")
        #endif
    }

    func testPhotoEditsStartFromTheOriginalAndRevert() async throws {
        for type in [UTType.jpeg, .heic] {
            let id = try await add(still: try makeStill(type: type, identifier: nil), video: nil)
            try await checkEditing(id, original: CGSize(width: 1200, height: 900))
        }
    }

    func testLivePhotoStaysLive() async throws {
        let identifier = UUID().uuidString
        let video = try await makeVideo(identifier: identifier)
        let id = try await add(still: try makeStill(type: .jpeg, identifier: identifier), video: video)
        XCTAssertTrue(fetch(id).mediaSubtypes.contains(.photoLive))
        try await checkEditing(id, original: CGSize(width: 1200, height: 900))
        XCTAssertTrue(fetch(id).mediaSubtypes.contains(.photoLive))
    }

    private func checkEditing(_ id: String, original: CGSize) async throws {
        let opened = try await editor.beginEditing(fetch(id))
        XCTAssertNil(opened.recipe)
        XCTAssertTrue(opened.startsFromOriginal)

        // An odd-sized crop with everything else in play.
        var recipe = EditRecipe(quarterTurns: 1, straighten: 7,
                                adjustments: ColorAdjustments(exposure: 20, warmth: 30))
        recipe.crop = CropArea(centerX: 0.5, centerY: 0.5, width: 0.5013, height: 0.4021)
        let expected = recipe.outputSize(for: original)
        try await editor.apply(recipe, to: opened.asset, input: opened.input, startsFromOriginal: true)
        XCTAssertEqual(size(id), expected)
        XCTAssertTrue(fetch(id).hasAdjustments)

        // Reopening gives back the recipe and the untouched original.
        let reopened = try await editor.beginEditing(fetch(id))
        XCTAssertEqual(reopened.recipe, recipe)
        XCTAssertEqual(try pixelSize(reopened.input), original)

        // A quick rotation adds to the recipe instead of flattening it.
        let isLive = fetch(id).mediaSubtypes.contains(.photoLive)
        let rotator: any AssetRotator = isLive ? LivePhotoRotator() : ImageRotator()
        try await editor.applyRotation(asset: fetch(id), clockwise: true, rotator: rotator)
        XCTAssertEqual(size(id), CGSize(width: expected.height, height: expected.width))
        let rotated = try await editor.beginEditing(fetch(id))
        XCTAssertEqual(rotated.recipe?.quarterTurns, 2)
        XCTAssertEqual(rotated.recipe?.adjustments, recipe.adjustments)

        // Resetting everything brings the original back.
        try await editor.apply(EditRecipe(), to: rotated.asset, input: rotated.input, startsFromOriginal: true)
        XCTAssertFalse(fetch(id).hasAdjustments)
        XCTAssertEqual(size(id), original)

        // A quick rotation of an unedited photo can be continued in Edit.
        try await editor.applyRotation(asset: fetch(id), clockwise: false, rotator: rotator)
        let quick = try await editor.beginEditing(fetch(id))
        XCTAssertEqual(quick.recipe, EditRecipe(quarterTurns: 3))
        XCTAssertEqual(try pixelSize(quick.input), original)
    }

    // MARK: - Helpers

    private func fetch(_ id: String) -> PHAsset {
        PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject!
    }

    private func size(_ id: String) -> CGSize {
        let asset = fetch(id)
        return CGSize(width: asset.pixelWidth, height: asset.pixelHeight)
    }

    private func pixelSize(_ input: PHContentEditingInput) throws -> CGSize {
        try CopySource(fileURL: XCTUnwrap(input.fullSizeImageURL), filename: "", captureDate: .now, owner: input).pixelSize
    }

    private func add(still: URL, video: URL?) async throws -> String {
        var id: String?
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, fileURL: still, options: nil)
            if let video { request.addResource(with: .pairedVideo, fileURL: video, options: nil) }
            id = request.placeholderForCreatedAsset?.localIdentifier
        }
        return try XCTUnwrap(id)
    }

    private func makeStill(type: UTType, identifier: String?) throws -> URL {
        let context = CGContext(data: nil, width: 1200, height: 900, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        for column in 0..<12 {
            context.setFillColor(CGColor(red: CGFloat(column) / 11, green: 0.5, blue: 0.3, alpha: 1))
            context.fill(CGRect(x: column * 100, y: 0, width: 100, height: 900))
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID()).\(type.preferredFilenameExtension!)")
        let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
        var properties = [CFString: Any]()
        if let identifier { properties[kCGImagePropertyMakerAppleDictionary] = ["17": identifier] }
        CGImageDestinationAddImage(destination, context.makeImage()!, properties as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    /// One second of video carrying the two marks that pair it with a still.
    private func makeVideo(identifier: String) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).mov")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let content = AVMutableMetadataItem()
        content.keySpace = .quickTimeMetadata
        content.key = "com.apple.quicktime.content.identifier" as NSString
        content.value = identifier as NSString
        content.dataType = "com.apple.metadata.datatype.UTF-8"
        writer.metadata = [content]

        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 800, AVVideoHeightKey: 600])
        let frames = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: 800, kCVPixelBufferHeightKey as String: 600])
        writer.add(video)

        var format: CMFormatDescription?
        CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
            allocator: nil, metadataType: kCMMetadataFormatType_Boxed, metadataSpecifications: [[
                kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String:
                    "mdta/com.apple.quicktime.still-image-time",
                kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String:
                    "com.apple.metadata.datatype.int8"]] as CFArray, formatDescriptionOut: &format)
        let metadata = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: format)
        let marks = AVAssetWriterInputMetadataAdaptor(assetWriterInput: metadata)
        writer.add(metadata)

        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let still = AVMutableMetadataItem()
        still.keySpace = .quickTimeMetadata
        still.key = "com.apple.quicktime.still-image-time" as NSString
        still.value = 0 as NSNumber
        still.dataType = "com.apple.metadata.datatype.int8"
        marks.append(AVTimedMetadataGroup(items: [still], timeRange: CMTimeRange(
            start: CMTime(value: 15, timescale: 30), duration: CMTime(value: 1, timescale: 30))))
        metadata.markAsFinished()
        for index in 0..<30 {
            while !video.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, frames.pixelBufferPool!, &buffer)
            frames.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 30))
        }
        video.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }
}
