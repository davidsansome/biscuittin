import CoreGraphics
import Foundation
import ImageIO
import UIKit

/// The file the Edit screen works from. It is only ever read.
///
/// Either a temporary export, deleted when the last reference goes away, or PhotoKit's own copy
/// of the original, which stays readable for as long as its `owner` is alive.
final class CopySource: @unchecked Sendable {
    let fileURL: URL
    /// The name the photo was imported with, for naming copies after it.
    let filename: String
    let captureDate: Date
    /// As displayed, with any EXIF orientation applied.
    let pixelSize: CGSize
    let byteCount: Int
    let hasLocation: Bool
    private let owner: AnyObject?

    init(fileURL: URL, filename: String, captureDate: Date, owner: AnyObject? = nil) throws {
        self.owner = owner
        self.fileURL = fileURL
        self.filename = filename
        self.captureDate = captureDate

        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else {
            if owner == nil { try? FileManager.default.removeItem(at: fileURL) }
            throw CopyError.unreadable
        }
        let orientation = (properties[kCGImagePropertyOrientation] as? UInt32)
            .flatMap(CGImagePropertyOrientation.init) ?? .up
        let isTurned = [.left, .leftMirrored, .right, .rightMirrored].contains(orientation)
        pixelSize = isTurned ? CGSize(width: height, height: width)
                             : CGSize(width: width, height: height)
        byteCount = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        hasLocation = !((properties[kCGImagePropertyGPSDictionary] as? [CFString: Any]) ?? [:]).isEmpty
    }

    deinit {
        if owner == nil { try? FileManager.default.removeItem(at: fileURL) }
    }
}

/// One finished copy, exactly as it would be shared or saved.
struct RenderedCopy: Sendable {
    let data: Data
    let pixelSize: CGSize
    let format: CopyFormat
    /// Nil for formats with no quality setting.
    let quality: Int?
    /// False only when a byte limit was set and even the smallest attempt was over it.
    let fitsLimit: Bool
    /// `data` decoded again, so what is shown includes the compression.
    let preview: UIImage
}

enum CopyError: LocalizedError {
    case unreadable
    case encodingFailed
    case unavailable

    var errorDescription: String? {
        switch self {
        case .unreadable: "This photo couldn’t be read."
        case .encodingFailed: "The copy couldn’t be created."
        case .unavailable: "This photo is no longer available."
        }
    }
}

/// Produces resized copies of one source (§13.5).
///
/// Knows nothing about the photo library: it reads a file and returns bytes, so nothing here can
/// change an original.
actor ImageCopyRenderer {
    private let source: CopySource
    /// The last scaled image. Moving the quality slider re-encodes the same pixels many times,
    /// and decoding the original is by far the slowest step.
    private var scaled: (longEdge: Int, image: CGImage)?
    /// What copies are made of: the photo with the crop and adjustments currently on screen.
    private var edit = EditRecipe()
    private var editedFullSize: CGImage?

    init(source: CopySource) {
        self.source = source
    }

    func render(_ settings: CopySettings, edit: EditRecipe = EditRecipe()) throws -> RenderedCopy {
        use(edit)
        let fullSize = edit.outputSize(for: source.pixelSize)
        let sourceLongEdge = Int(max(fullSize.width, fullSize.height))
        let longEdge = min(settings.longEdge, sourceLongEdge)
        let metadata = Self.metadata(from: source.fileURL, keepsLocation: !settings.removesLocation)
        let format = settings.format

        let attempt: CopyLimitSearch.Attempt
        if let byteLimit = settings.byteLimit {
            attempt = try CopyLimitSearch.best(byteLimit: byteLimit, longEdge: longEdge,
                                               hasQuality: format.hasQuality) { edge, quality in
                try Self.encode(scaledImage(longEdge: edge), format: format,
                                quality: quality, metadata: metadata)
            }
        } else {
            let data = try Self.encode(scaledImage(longEdge: longEdge), format: format,
                                       quality: settings.quality, metadata: metadata)
            attempt = .init(data: data, longEdge: longEdge, quality: settings.quality)
        }

        return RenderedCopy(data: attempt.data,
                            pixelSize: CopySize.fitting(fullSize, longEdge: attempt.longEdge),
                            format: format,
                            quality: format.hasQuality ? attempt.quality : nil,
                            fitsLimit: settings.byteLimit.map { attempt.data.count <= $0 } ?? true,
                            preview: try Self.decode(attempt.data))
    }

    /// The same picture before resizing and compression, for comparing against. Capped, since
    /// it is only ever looked at.
    func uncompressedPreview(edit: EditRecipe) throws -> UIImage {
        use(edit)
        let size = edit.outputSize(for: source.pixelSize)
        return UIImage(cgImage: try makeScaledImage(longEdge: min(4096, Int(max(size.width, size.height)))))
    }

    /// The unedited photo at a size suited to live editing.
    func workingImage(longEdge: Int) throws -> CGImage {
        try Self.scaledImage(from: source, longEdge: longEdge)
    }

    private func use(_ edit: EditRecipe) {
        guard edit != self.edit else { return }
        self.edit = edit
        scaled = nil
        editedFullSize = nil
    }

    private func scaledImage(longEdge: Int) throws -> CGImage {
        if let scaled, scaled.longEdge == longEdge { return scaled.image }
        scaled = nil
        let image = try makeScaledImage(longEdge: longEdge)
        scaled = (longEdge, image)
        return image
    }

    private func makeScaledImage(longEdge: Int) throws -> CGImage {
        guard !edit.isIdentity else { return try Self.scaledImage(from: source, longEdge: longEdge) }
        let fullSize = try editedFullSize ?? EditRenderer.render(edit, fileURL: source.fileURL)
        editedFullSize = fullSize
        let target = CopySize.fitting(CGSize(width: fullSize.width, height: fullSize.height), longEdge: longEdge)
        guard Int(target.width) != fullSize.width || Int(target.height) != fullSize.height else { return fullSize }
        return try Self.redraw(fullSize, size: target, background: nil)
    }

    // MARK: - Pixels

    private static func scaledImage(from source: CopySource, longEdge: Int) throws -> CGImage {
        let target = CopySize.fitting(source.pixelSize, longEdge: longEdge)
        guard let imageSource = CGImageSourceCreateWithURL(source.fileURL as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(imageSource, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: Int(max(target.width, target.height))
              ] as CFDictionary) else {
            throw CopyError.unreadable
        }
        // ImageIO takes only a longest side and may round the other one differently. The size
        // on screen is a promise, so make it exact.
        guard image.width != Int(target.width) || image.height != Int(target.height) else { return image }
        return try redraw(image, size: target, background: nil)
    }

    static func redraw(_ image: CGImage, size: CGSize, background: CGColor?) throws -> CGImage {
        let colorSpace = image.colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil }
            ?? CGColorSpace(name: CGColorSpace.sRGB)!
        let alpha: CGImageAlphaInfo = background == nil && image.hasAlpha ? .premultipliedLast : .noneSkipLast
        guard let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height),
                                      bitsPerComponent: 8, bytesPerRow: 0, space: colorSpace,
                                      bitmapInfo: alpha.rawValue) else {
            throw CopyError.encodingFailed
        }
        let bounds = CGRect(origin: .zero, size: size)
        if let background {
            context.setFillColor(background)
            context.fill(bounds)
        }
        context.interpolationQuality = .high
        context.draw(image, in: bounds)
        guard let result = context.makeImage() else { throw CopyError.encodingFailed }
        return result
    }

    private static func encode(_ image: CGImage, format: CopyFormat, quality: Int,
                               metadata: [CFString: Any]) throws -> Data {
        var image = image
        if format == .jpeg, image.hasAlpha {
            // JPEG has no transparency; white is what a page behind the image usually is.
            image = try redraw(image, size: CGSize(width: image.width, height: image.height),
                               background: CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, format.type.identifier as CFString, 1, nil) else {
            throw CopyError.encodingFailed
        }
        var properties = metadata
        if format.hasQuality {
            properties[kCGImageDestinationLossyCompressionQuality] = Double(quality) / 100
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw CopyError.encodingFailed }
        return data as Data
    }

    private static func decode(_ data: Data) throws -> UIImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else {
            throw CopyError.encodingFailed
        }
        return UIImage(cgImage: image)
    }

    // MARK: - Metadata

    /// Metadata worth carrying to a copy. An allow-list, because much of a camera file's
    /// metadata is false for the copy: Apple's maker note pairs a Live Photo with its video,
    /// and pixel dimensions, subject area and orientation describe the original's pixels.
    static func metadata(from url: URL, keepsLocation: Bool) -> [CFString: Any] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return [:] }

        var kept = [CFString: Any]()
        if var exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            [kCGImagePropertyExifPixelXDimension, kCGImagePropertyExifPixelYDimension,
             kCGImagePropertyExifSubjectArea, kCGImagePropertyExifSubjectLocation,
             kCGImagePropertyExifMakerNote].forEach { exif[$0] = nil }
            kept[kCGImagePropertyExifDictionary] = exif
        }
        if var tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = nil
            kept[kCGImagePropertyTIFFDictionary] = tiff
        }
        // IPTC goes with GPS: it can name the city and street in words.
        if keepsLocation {
            kept[kCGImagePropertyGPSDictionary] = properties[kCGImagePropertyGPSDictionary]
            kept[kCGImagePropertyIPTCDictionary] = properties[kCGImagePropertyIPTCDictionary]
        }
        return kept
    }
}

extension CGImage {
    var hasAlpha: Bool {
        switch alphaInfo {
        case .none, .noneSkipFirst, .noneSkipLast: false
        default: true
        }
    }
}
