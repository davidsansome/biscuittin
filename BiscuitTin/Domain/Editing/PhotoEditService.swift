import CoreLocation
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers

/// A photo opened in the Edit screen.
struct EditSession {
    enum Target {
        /// Saving updates this photo, and iOS keeps its original.
        case photo(PHAsset, PHContentEditingInput, startsFromOriginal: Bool)
        /// There is nothing on this device to update, or it can't be changed.
        case newPhoto
    }

    let asset: Asset
    let source: CopySource
    /// What was saved last time, still to be applied to `source`.
    let recipe: EditRecipe
    let target: Target

    var savesAsNewPhoto: Bool {
        if case .newPhoto = target { true } else { false }
    }
}

/// Opens photos for editing and saves the result (§13.5).
final class PhotoEditService: @unchecked Sendable {
    private let editor: LocalAssetEditor
    private let copies: PhotoCopyService

    init(editor: LocalAssetEditor, copies: PhotoCopyService) {
        self.editor = editor
        self.copies = copies
    }

    /// - Parameter readOnly: for photos that can only be copied, such as a partner's.
    func open(_ asset: Asset, readOnly: Bool) async throws -> EditSession {
        if !readOnly, let identifier = asset.localIdentifier,
           let phAsset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject,
           phAsset.canPerform(.content) {
            do {
                let editing = try await editor.beginEditing(phAsset)
                if let url = editing.input.fullSizeImageURL {
                    let name = PHAssetResource.assetResources(for: phAsset)
                        .first { $0.type == .photo }?.originalFilename ?? url.lastPathComponent
                    let source = try CopySource(fileURL: url, filename: name,
                                                captureDate: asset.stub.captureDate, owner: editing.input)
                    return EditSession(asset: asset, source: source, recipe: editing.recipe ?? EditRecipe(),
                                       target: .photo(editing.asset, editing.input,
                                                      startsFromOriginal: editing.startsFromOriginal))
                }
            } catch let error where !(error is CancellationError) {
                // Resizing and saving a new photo need only the bytes.
                Log.device("ui", "photo can't be edited in place: \(error)")
            }
        }
        return EditSession(asset: asset, source: try await copies.source(for: asset),
                           recipe: EditRecipe(), target: .newPhoto)
    }

    func save(_ recipe: EditRecipe, in session: EditSession) async throws {
        switch session.target {
        case let .photo(phAsset, input, startsFromOriginal):
            try await editor.apply(recipe, to: phAsset, input: input, startsFromOriginal: startsFromOriginal)
        case .newPhoto:
            let source = session.source
            let type = Self.newPhotoType(for: source.fileURL)
            let url = try await Task.detached(priority: .userInitiated) {
                try EditRenderer.write(recipe, source: source.fileURL, type: type, keepsIdentity: false)
            }.value
            defer { try? FileManager.default.removeItem(at: url) }
            let coordinate = source.hasLocation ? session.asset.stub.coordinate : nil
            try await copies.saveToLibrary(
                fileURL: url, type: type, filename: Self.newPhotoName(for: source.filename, type: type),
                captureDate: source.captureDate,
                location: coordinate.map { CLLocation(latitude: $0.latitude, longitude: $0.longitude) })
        }
    }

    /// The source's own format where it can be written, otherwise JPEG.
    private static func newPhotoType(for url: URL) -> UTType {
        let type = CGImageSourceCreateWithURL(url as CFURL, nil)
            .flatMap { CGImageSourceGetType($0) as String? }.flatMap { UTType($0) }
        return type.flatMap { [.jpeg, .heic, .png].contains($0) ? $0 : nil } ?? .jpeg
    }

    static func newPhotoName(for original: String, type: UTType) -> String {
        let stem = ((original as NSString).lastPathComponent as NSString).deletingPathExtension
        let fileExtension = type == .jpeg ? "jpg" : type.preferredFilenameExtension ?? "jpg"
        return "\(stem.isEmpty || stem == "/" ? "Photo" : stem)-edited.\(fileExtension)"
    }
}
