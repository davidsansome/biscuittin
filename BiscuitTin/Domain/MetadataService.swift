import Foundation
import Photos
import AVFoundation
import ImageIO
import CoreLocation

/// Builds `AssetMetadata` for the info sheet (requirement 9).
///
/// EXIF is read through `PHContentEditingInput`'s file URL and `CGImageSource`, which parses
/// only the metadata headers — decoding a 48-megapixel image just to read its aperture would
/// violate §14 P3. Everything here is async and off the main thread.
final class MetadataService: @unchecked Sendable {
    private let resolver: PHAssetResolver

    init(resolver: PHAssetResolver) {
        self.resolver = resolver
    }

    /// `isComplete` is false when the original is only in iCloud and `allowsNetwork` ruled out
    /// downloading it, which leaves out whatever is read from the file itself.
    func metadata(for asset: Asset,
                  allowsNetwork: Bool) async -> (metadata: AssetMetadata, isComplete: Bool) {
        var metadata = AssetMetadata(stub: asset.stub)
        var isComplete = true

        if let localIdentifier = asset.localIdentifier,
           let phAsset = resolver.resolve(localIdentifier) {
            isComplete = await enrich(&metadata, from: phAsset, allowsNetwork: allowsNetwork)
        }
        // M5: fall back to the cached Immich `exif_json` for remote-only assets, and let
        // local values win per-field when both facets exist.

        return (metadata, isComplete)
    }

    // MARK: - PhotoKit

    private func enrich(_ metadata: inout AssetMetadata,
                        from phAsset: PHAsset,
                        allowsNetwork: Bool) async -> Bool {
        metadata.captureDate = phAsset.creationDate ?? metadata.captureDate
        metadata.pixelSize = CGSize(width: phAsset.pixelWidth, height: phAsset.pixelHeight)
        if phAsset.mediaType == .video {
            metadata.durationSeconds = phAsset.duration
        }
        if let location = phAsset.location {
            metadata.coordinate = location.coordinate
        }

        let primary = LocalAssetExporter.primaryResource(for: phAsset)
        metadata.fileName = primary?.originalFilename
        let size = LocalAssetExporter.estimatedByteCount(for: phAsset)
        if size > 0 {
            metadata.fileSizeBytes = size
        }

        switch phAsset.mediaType {
        case .video:
            return await enrichFromVideo(&metadata, phAsset: phAsset, allowsNetwork: allowsNetwork)
        default:
            return await enrichFromImageProperties(&metadata, phAsset: phAsset,
                                                   allowsNetwork: allowsNetwork)
        }
    }

    /// Reads EXIF/TIFF/GPS dictionaries without decoding pixel data.
    private func enrichFromImageProperties(_ metadata: inout AssetMetadata,
                                           phAsset: PHAsset,
                                           allowsNetwork: Bool) async -> Bool {
        guard let url = await fullSizeImageURL(for: phAsset, allowsNetwork: allowsNetwork),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return false }

        if let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            metadata.lensModel = exif[kCGImagePropertyExifLensModel] as? String
            metadata.fNumber = exif[kCGImagePropertyExifFNumber] as? Double
            metadata.exposureSeconds = exif[kCGImagePropertyExifExposureTime] as? Double
            metadata.focalLengthMM = exif[kCGImagePropertyExifFocalLength] as? Double
            if let isoValues = exif[kCGImagePropertyExifISOSpeedRatings] as? [Int] {
                metadata.iso = isoValues.first
            }
        }
        if let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            metadata.cameraMake = tiff[kCGImagePropertyTIFFMake] as? String
            metadata.cameraModel = tiff[kCGImagePropertyTIFFModel] as? String
        }
        // `PHAsset.pixelWidth`/`pixelHeight` are already display-oriented; only fall back to raw
        // container dimensions when we don't have oriented dimensions yet.
        if metadata.pixelSize == nil,
           let width = properties[kCGImagePropertyPixelWidth] as? Int,
           let height = properties[kCGImagePropertyPixelHeight] as? Int {
            let orientation = (properties[kCGImagePropertyOrientation] as? UInt32)
                .flatMap(CGImagePropertyOrientation.init(rawValue:))
            let swapped: Bool = switch orientation {
            case .left, .right, .leftMirrored, .rightMirrored: true
            default: false
            }
            metadata.pixelSize = swapped
                ? CGSize(width: height, height: width)
                : CGSize(width: width, height: height)
        }
        return true
    }

    private func enrichFromVideo(_ metadata: inout AssetMetadata,
                                 phAsset: PHAsset,
                                 allowsNetwork: Bool) async -> Bool {
        guard let avAsset = await avAsset(for: phAsset, allowsNetwork: allowsNetwork) else { return false }

        if let duration = try? await avAsset.load(.duration) {
            metadata.durationSeconds = CMTimeGetSeconds(duration)
        }
        if let track = try? await avAsset.loadTracks(withMediaType: .video).first,
           let size = try? await track.load(.naturalSize),
           let transform = try? await track.load(.preferredTransform) {
            let oriented = size.applying(transform)
            let width = abs(oriented.width)
            let height = abs(oriented.height)
            if width > 0 && height > 0 {
                metadata.pixelSize = CGSize(width: width, height: height)
            }
        }
        if let common = try? await avAsset.load(.commonMetadata) {
            for item in common where item.commonKey == .commonKeyModel {
                metadata.cameraModel = try? await item.load(.stringValue)
            }
            for item in common where item.commonKey == .commonKeyMake {
                metadata.cameraMake = try? await item.load(.stringValue)
            }
        }
        return true
    }

    // MARK: - PhotoKit async bridges

    private func fullSizeImageURL(for phAsset: PHAsset, allowsNetwork: Bool) async -> URL? {
        let box = CancellableRequestBox<PHContentEditingInputRequestID>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let options = PHContentEditingInputRequestOptions()
                options.isNetworkAccessAllowed = allowsNetwork
                let requestID = phAsset.requestContentEditingInput(with: options) { input, _ in
                    continuation.resume(returning: input?.fullSizeImageURL)
                }
                box.store(requestID) { phAsset.cancelContentEditingInputRequest($0) }
            }
        } onCancel: {
            box.cancel { phAsset.cancelContentEditingInputRequest($0) }
        }
    }

    private func avAsset(for phAsset: PHAsset, allowsNetwork: Bool) async -> AVAsset? {
        let box = CancellableRequestBox<PHImageRequestID>()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let options = PHVideoRequestOptions()
                options.isNetworkAccessAllowed = allowsNetwork
                options.deliveryMode = .fastFormat
                let requestID = PHImageManager.default().requestAVAsset(forVideo: phAsset, options: options) { asset, _, _ in
                    continuation.resume(returning: asset)
                }
                box.store(requestID) { PHImageManager.default().cancelImageRequest($0) }
            }
        } onCancel: {
            box.cancel { PHImageManager.default().cancelImageRequest($0) }
        }
    }

    // MARK: - Reverse geocoding (no location permission required for EXIF coordinates)

    func placeName(for coordinate: CLLocationCoordinate2D) async -> String? {
        let location = CLLocation(latitude: coordinate.latitude, longitude: coordinate.longitude)
        let geocoder = CLGeocoder()
        guard let placemark = try? await geocoder.reverseGeocodeLocation(location).first else {
            return nil
        }
        let parts = [placemark.locality ?? placemark.name,
                     placemark.administrativeArea,
                     placemark.country].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }
}
