import Foundation
import Photos
import CoreImage
import ImageIO
import UniformTypeIdentifiers

/// Rotates still images by 90° (DESIGN.md D10).
///
/// Rotates *pixels* rather than flipping the EXIF orientation flag, because **PhotoKit requires
/// it**: edited asset content "must incorporate (or 'bake in') the intended orientation… the
/// orientation metadata that you write must declare the 'up' orientation, and the image data
/// must appear right-side up when presented without orientation metadata." A rendition carrying
/// the rotation in its flag instead is rejected with `PHPhotosError.invalidResource` — measured,
/// for both HEIC and JPEG.
///
/// Note this is *not* an Immich limitation. Immich honours the flag perfectly well: an image
/// uploaded with orientation 6 comes back with swapped display dimensions and a correctly
/// rotated server-side thumbnail. An earlier version of this comment blamed Immich; that was
/// wrong. The cost of the re-encode is generational loss on repeated rotations of one photo.
///
/// The source's EXIF orientation is applied first and the output is written with orientation 1,
/// so rotations never compound incorrectly.
struct ImageRotator: AssetRotator {
    let supportedKind: MediaKind = .image

    /// Shared across rotations: creating a GPU `CIContext` allocates shader caches and Metal
    /// state, and `CIContext` is documented thread-safe for concurrent `createCGImage` calls.
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    func rotateLocal(input: PHContentEditingInput,
                     clockwise: Bool,
                     outputType: UTType) async throws -> URL {
        guard let url = input.fullSizeImageURL else { throw RotationError.missingImageSource }
        // Must be the type PhotoKit asked for, not the source's: iOS requests a JPEG rendition
        // for a HEIC original, and handing it HEIC bytes fails with invalidResource.
        return try rotate(fileURL: url, clockwise: clockwise, preferredUTI: outputType.identifier)
    }

    func rotateRemoteOriginal(fileURL: URL, clockwise: Bool) async throws -> URL {
        try rotate(fileURL: fileURL, clockwise: clockwise, preferredUTI: nil)
    }

    // MARK: - Implementation

    func rotate(fileURL: URL, clockwise: Bool, preferredUTI: String?) throws -> URL {
        if let animation = Self.animation(at: fileURL) {
            // PhotoKit may ask for a JPEG, and some formats can be read but not written.
            guard let type = UTType(animation.type), [.gif, .png].contains(type),
                  outputType(preferredUTI: preferredUTI, sourceURL: fileURL) == type else {
                throw RotationError.animationWouldBeLost
            }
            return try Self.rotateFrames(of: animation.source, type: type, turns: clockwise ? 1 : 3)
        }
        // `.applyOrientationProperty` bakes any existing EXIF orientation into the pixel data,
        // so the transform below always operates on what the user actually sees.
        guard let source = CIImage(contentsOf: fileURL,
                                   options: [.applyOrientationProperty: true]) else {
            throw RotationError.missingImageSource
        }

        // CIImage works in a y-up coordinate space, so an on-screen *clockwise* turn is a
        // negative angle here. Verified visually: a band along the bottom edge must end up on
        // the left edge after a clockwise rotation.
        let angle: CGFloat = clockwise ? -.pi / 2 : .pi / 2
        let rotated = source.transformed(by: CGAffineTransform(rotationAngle: angle))
        // Rotation moves the extent off the origin; bring it back so the render region is valid.
        let normalized = rotated.transformed(
            by: CGAffineTransform(translationX: -rotated.extent.origin.x,
                                  y: -rotated.extent.origin.y))

        guard let cgImage = Self.ciContext.createCGImage(normalized, from: normalized.extent) else {
            throw RotationError.renderFailed
        }

        let type = outputType(preferredUTI: preferredUTI, sourceURL: fileURL)
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("rotate-\(UUID().uuidString)")
            .appendingPathExtension(type.preferredFilenameExtension ?? "jpg")

        guard let destination = CGImageDestinationCreateWithURL(outputURL as CFURL,
                                                                type.identifier as CFString,
                                                                1, nil) else {
            throw RotationError.renderFailed
        }

        var properties = sourceProperties(of: fileURL)
        // The rotation is now in the pixels, so the file must declare the identity orientation.
        properties[kCGImagePropertyOrientation] = CGImagePropertyOrientation.up.rawValue
        properties[kCGImagePropertyTIFFDictionary] = stripOrientation(
            properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
        properties[kCGImageDestinationLossyCompressionQuality] = 0.92

        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: outputURL)
            throw RotationError.renderFailed
        }
        return outputURL
    }

    /// Set for a file with several frames to play. HEIC files can also hold several images, but
    /// those are not frames.
    private static func animation(at url: URL) -> (source: CGImageSource, type: String)? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 1,
              let type = CGImageSourceGetType(source) as String?,
              [UTType.gif.identifier, UTType.png.identifier, UTType.webP.identifier, "public.heics"].contains(type) else { return nil }
        return (source, type)
    }

    /// Turns every frame of an animated file, or returns nil if it is not one.
    static func rotateAnimation(at url: URL, turns: Int, type: UTType) throws -> URL? {
        guard let animation = animation(at: url) else { return nil }
        guard animation.type == type.identifier, [.gif, .png].contains(type) else { throw RotationError.animationWouldBeLost }
        return try rotateFrames(of: animation.source, type: type, turns: turns)
    }

    /// Each frame keeps its own properties, which hold how long it is shown.
    private static func rotateFrames(of source: CGImageSource, type: UTType, turns: Int) throws -> URL {
        let count = CGImageSourceGetCount(source)
        let outputURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("rotate-\(UUID().uuidString)")
            .appendingPathExtension(type.preferredFilenameExtension ?? "gif")
        guard let destination = CGImageDestinationCreateWithURL(outputURL as CFURL, type.identifier as CFString,
                                                                count, nil) else { throw RotationError.renderFailed }
        // How often the animation repeats.
        if let properties = CGImageSourceCopyProperties(source, nil) {
            CGImageDestinationSetProperties(destination, properties)
        }
        // Or the source keeps every decoded frame until the end.
        let uncached = [kCGImageSourceShouldCache: false] as CFDictionary
        var isFinished = false
        defer { if !isFinished { try? FileManager.default.removeItem(at: outputURL) } }
        let turn: CGImagePropertyOrientation = [.up, .right, .down, .left][((turns % 4) + 4) % 4]
        for index in 0..<count {
            try autoreleasepool {
                guard let frame = CGImageSourceCreateImageAtIndex(source, index, uncached) else { throw RotationError.renderFailed }
                var properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any] ?? [:]
                let orientation = (properties[kCGImagePropertyOrientation] as? UInt32)
                    .flatMap(CGImagePropertyOrientation.init(rawValue:)) ?? .up
                let turned = CIImage(cgImage: frame).oriented(orientation).oriented(turn)
                guard let output = ciContext.createCGImage(turned, from: turned.extent) else {
                    throw RotationError.renderFailed
                }
                properties[kCGImagePropertyOrientation] = CGImagePropertyOrientation.up.rawValue
                if let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                    properties[kCGImagePropertyTIFFDictionary] = tiff.filter { $0.key != kCGImagePropertyTIFFOrientation }
                }
                CGImageDestinationAddImage(destination, output, properties as CFDictionary)
            }
        }
        isFinished = CGImageDestinationFinalize(destination)
        guard isFinished else { throw RotationError.renderFailed }
        return outputURL
    }

    /// Resolves the container to encode into.
    ///
    /// `preferredUTI` wins when given — for a PhotoKit rendition that is the type
    /// `renderedContentURL` demands, which is not necessarily the source's. Only the remote
    /// path leaves it nil, where keeping the original container is right.
    private func outputType(preferredUTI: String?, sourceURL: URL) -> UTType {
        if let preferredUTI, let type = UTType(preferredUTI), type.isSubtype(of: .image) {
            return type
        }
        if let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
           let identifier = CGImageSourceGetType(source) as String?,
           let type = UTType(identifier) {
            return type
        }
        return .jpeg
    }

    /// Carries EXIF, GPS and camera metadata across the re-encode.
    private func sourceProperties(of url: URL) -> [CFString: Any] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return [:] }
        return properties
    }

    private func stripOrientation(_ tiff: [CFString: Any]?) -> [CFString: Any]? {
        guard var tiff else { return nil }
        tiff[kCGImagePropertyTIFFOrientation] = CGImagePropertyOrientation.up.rawValue
        return tiff
    }
}
