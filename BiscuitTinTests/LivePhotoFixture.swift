import AVFoundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

/// Files that make up a real Live Photo: a still and a video sharing a content identifier.
enum LivePhotoFixture {
    static func makeStill(type: UTType, identifier: String?) throws -> URL {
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

    /// Solid blue, unlike anything in the still, so a playing video can be told from it.
    private static func fill(_ buffer: CVPixelBuffer, blue: UInt8) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        var pixel: [UInt8] = [blue, 0, 0, 255]
        memset_pattern4(CVPixelBufferGetBaseAddress(buffer)!, &pixel, CVPixelBufferGetDataSize(buffer))
    }

    /// One second of video carrying the two marks that pair it with a still.
    static func makeVideo(identifier: String) async throws -> URL {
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
            fill(buffer!, blue: UInt8(80 + index * 5))
            frames.append(buffer!, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 30))
        }
        video.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return url
    }
}
