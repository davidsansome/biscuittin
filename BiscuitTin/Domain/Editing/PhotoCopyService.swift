import CoreLocation
import Foundation
import Photos
import UniformTypeIdentifiers

/// Fetches the photo a copy is made from, and saves finished copies (§13.5).
///
/// Deliberately has no access to `LocalAssetEditor` or to a change request for an existing
/// asset. `saveToLibrary` can only add a photo, so the original cannot be overwritten from here.
final class PhotoCopyService: @unchecked Sendable {
    private let resolver: PHAssetResolver
    private let exporter: LocalAssetExporter
    private let remoteLibrary: RemoteLibraryService

    init(resolver: PHAssetResolver, exporter: LocalAssetExporter, remoteLibrary: RemoteLibraryService) {
        self.resolver = resolver
        self.exporter = exporter
        self.remoteLibrary = remoteLibrary
    }

    /// Prefers this device's file, which includes any edits, and downloads from the server
    /// only when there is none. For a Live Photo this is its still.
    func source(for asset: Asset) async throws -> CopySource {
        if let localIdentifier = asset.localIdentifier, let phAsset = resolver.resolve(localIdentifier) {
            let export = try await exporter.export(asset: phAsset)
            // An edited photo's exported file is called "FullSizeRender"; use the real name.
            let imported = PHAssetResource.assetResources(for: phAsset)
                .first { $0.type == .photo }?.originalFilename
            return try CopySource(fileURL: export.fileURL,
                                  filename: imported ?? export.filename,
                                  captureDate: asset.stub.captureDate)
        }
        guard let immichID = asset.immichID else { throw CopyError.unavailable }
        let download = try await remoteLibrary.downloadOriginal(immichID: immichID)
        return try CopySource(fileURL: download.fileURL, filename: download.filename,
                              captureDate: asset.stub.captureDate)
    }

    /// Adds `copy` as a new photo, dated like the original so the two sit together.
    func saveToLibrary(_ copy: RenderedCopy, filename: String, captureDate: Date,
                       location: CLLocation?) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = filename
            options.uniformTypeIdentifier = copy.format.type.identifier
            request.addResource(with: .photo, data: copy.data, options: options)
            request.creationDate = captureDate
            request.location = location
        }
    }

    func saveToLibrary(fileURL: URL, type: UTType, filename: String, captureDate: Date,
                       location: CLLocation?) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            let options = PHAssetResourceCreationOptions()
            options.originalFilename = filename
            options.uniformTypeIdentifier = type.identifier
            request.addResource(with: .photo, fileURL: fileURL, options: options)
            request.creationDate = captureDate
            request.location = location
        }
    }

    /// "IMG_1234.HEIC" at 2048 × 1536 becomes "IMG_1234-2048x1536.jpg". Plain characters only,
    /// because upload forms can be fussy about names.
    static func filename(for original: String, size: CGSize, format: CopyFormat) -> String {
        let stem = ((original as NSString).lastPathComponent as NSString).deletingPathExtension
        let name = stem.isEmpty || stem == "/" ? "Photo" : stem
        return "\(name)-\(Int(size.width))x\(Int(size.height)).\(format.fileExtension)"
    }
}
