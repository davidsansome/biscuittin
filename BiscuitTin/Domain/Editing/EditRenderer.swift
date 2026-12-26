import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Turns an `EditRecipe` into pixels (§13.5).
enum EditRenderer {
    /// Shared: a context holds GPU state that is costly to create, and is safe to use from
    /// several threads.
    private static let context = CIContext(options: [.useSoftwareRenderer: false])
    private static let tableSize = 33
    private static let tableCache = TableCache()

    /// Works on an image of any size, since recipes are stored as fractions.
    static func apply(_ recipe: EditRecipe, to input: CIImage) -> CIImage {
        let extent = input.extent
        var image = extent.origin == .zero
            ? input : input.transformed(by: CGAffineTransform(translationX: -extent.minX, y: -extent.minY))
        image = applyColor(recipe.adjustments, to: image)
        guard recipe.changesGeometry else { return image }

        let (transform, size) = recipe.geometry(for: extent.size)
        // Core Image's y axis points up and the recipe's points down.
        func flipped(_ height: CGFloat) -> CGAffineTransform {
            CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: height)
        }
        let upright = flipped(extent.height).concatenating(transform).concatenating(flipped(size.height))
        // Extended first, so that edge pixels are not blended with transparency.
        return image.clampedToExtent().transformed(by: upright).cropped(to: CGRect(origin: .zero, size: size))
    }

    private static func applyColor(_ adjustments: ColorAdjustments, to image: CIImage) -> CIImage {
        guard !adjustments.isIdentity else { return image }
        let filter = CIFilter.colorCubeWithColorSpace()
        filter.inputImage = image
        filter.cubeDimension = Float(tableSize)
        filter.cubeData = tableCache.table(for: adjustments) { table(for: adjustments) }
        filter.colorSpace = CGColorSpace(name: CGColorSpace.displayP3)!
        return filter.outputImage ?? image
    }

    private static func table(for adjustments: ColorAdjustments) -> Data {
        let n = tableSize
        var values = [Float](repeating: 1, count: n * n * n * 4)
        values.withUnsafeMutableBufferPointer { buffer in
            var index = 0
            let step = 1 / Double(n - 1)
            for b in 0..<n {
                for g in 0..<n {
                    for r in 0..<n {
                        let color = adjustments.apply(Double(r) * step, Double(g) * step, Double(b) * step)
                        buffer[index] = Float(color.0)
                        buffer[index + 1] = Float(color.1)
                        buffer[index + 2] = Float(color.2)
                        index += 4
                    }
                }
            }
        }
        return values.withUnsafeBytes { Data($0) }
    }

    /// Keeps the latest table, because every frame of a Live Photo asks for the same one.
    private final class TableCache: @unchecked Sendable {
        private let lock = NSLock()
        private var latest: (ColorAdjustments, Data)?

        func table(for key: ColorAdjustments, make: () -> Data) -> Data {
            lock.lock(); defer { lock.unlock() }
            if let latest, latest.0 == key { return latest.1 }
            let data = make()
            latest = (key, data)
            return data
        }
    }

    // MARK: - Rendering

    static func render(_ recipe: EditRecipe, image: CGImage) throws -> CGImage {
        guard !recipe.isIdentity else { return image }
        return try rasterize(apply(recipe, to: CIImage(cgImage: image)),
                             colorSpace: image.colorSpace, isOpaque: !image.hasAlpha)
    }

    /// Renders at full size from the file, with its EXIF orientation applied.
    static func render(_ recipe: EditRecipe, fileURL: URL) throws -> CGImage {
        guard let image = CIImage(contentsOf: fileURL, options: [.applyOrientationProperty: true]) else {
            throw CopyError.unreadable
        }
        let hasAlpha = image.properties[kCGImagePropertyHasAlpha as String] as? Bool ?? false
        return try rasterize(apply(recipe, to: image), colorSpace: image.colorSpace, isOpaque: !hasAlpha)
    }

    private static func rasterize(_ image: CIImage, colorSpace: CGColorSpace?, isOpaque: Bool) throws -> CGImage {
        let output = colorSpace.flatMap { $0.model == .rgb && $0.supportsOutput ? $0 : nil }
            ?? CGColorSpace(name: CGColorSpace.sRGB)!
        guard let rendered = context.createCGImage(image, from: image.extent, format: .RGBA8,
                                                   colorSpace: output) else {
            throw CopyError.encodingFailed
        }
        // Core Image always returns an alpha channel. Say so when it holds nothing, or encoders
        // store it and JPEG output takes a needless detour to flatten it.
        guard isOpaque, let provider = rendered.dataProvider else { return rendered }
        return CGImage(width: rendered.width, height: rendered.height,
                       bitsPerComponent: rendered.bitsPerComponent, bitsPerPixel: rendered.bitsPerPixel,
                       bytesPerRow: rendered.bytesPerRow, space: output,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
            ?? rendered
    }

    /// Renders and encodes the full-size result, for saving.
    ///
    /// - Parameter keepsIdentity: true when this replaces the photo's own rendition. A new photo
    ///   must not take the metadata that ties the original to, say, its Live Photo video.
    static func write(_ recipe: EditRecipe, source: URL, type: UTType, keepsIdentity: Bool) throws -> URL {
        // Rotating again starts from the original, which can be animated.
        if keepsIdentity, recipe == EditRecipe(quarterTurns: recipe.quarterTurns),
           let animated = try ImageRotator.rotateAnimation(at: source, turns: recipe.quarterTurns, type: type) {
            return animated
        }
        var image = try render(recipe, fileURL: source)
        if type == .jpeg, image.hasAlpha {
            // As in resized copies: JPEG has no transparency.
            image = try ImageCopyRenderer.redraw(image, size: CGSize(width: image.width, height: image.height),
                                                 background: CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("edit-\(UUID().uuidString)")
            .appendingPathExtension(type.preferredFilenameExtension ?? "jpg")
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            throw CopyError.encodingFailed
        }
        var properties = keepsIdentity
            ? fullMetadata(of: source) : ImageCopyRenderer.metadata(from: source, keepsLocation: true)
        // Orientation and crop are in the pixels now; PhotoKit rejects a rendition that says
        // otherwise.
        properties[kCGImagePropertyOrientation] = CGImagePropertyOrientation.up.rawValue
        properties[kCGImageDestinationLossyCompressionQuality] = 0.92
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: url)
            throw CopyError.encodingFailed
        }
        return url
    }

    private static func fullMetadata(of url: URL) -> [CFString: Any] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              var properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return [:] }
        if var tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = CGImagePropertyOrientation.up.rawValue
            properties[kCGImagePropertyTIFFDictionary] = tiff
        }
        if var exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            [kCGImagePropertyExifPixelXDimension, kCGImagePropertyExifPixelYDimension,
             kCGImagePropertyExifSubjectArea, kCGImagePropertyExifSubjectLocation].forEach { exif[$0] = nil }
            properties[kCGImagePropertyExifDictionary] = exif
        }
        return properties
    }

    // MARK: - Auto

    static func automaticAdjustments(for image: CGImage, recipe: EditRecipe) throws -> ColorAdjustments {
        var geometry = recipe
        geometry.adjustments = ColorAdjustments()
        let cropped = try render(geometry, image: image)
        let side = 64
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(data: &pixels, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: side * 4, space: CGColorSpace(name: CGColorSpace.displayP3)!,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw CopyError.encodingFailed
        }
        context.interpolationQuality = .medium
        context.draw(cropped, in: CGRect(x: 0, y: 0, width: side, height: side))
        let lumas = stride(from: 0, to: pixels.count, by: 4).map {
            ColorAdjustments.luma(Double(pixels[$0]) / 255, Double(pixels[$0 + 1]) / 255, Double(pixels[$0 + 2]) / 255)
        }
        return .automatic(for: lumas)
    }
}
