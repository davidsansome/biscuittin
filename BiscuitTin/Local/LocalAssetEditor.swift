import Foundation
import Photos
import UniformTypeIdentifiers

/// Applies edits to the device photo library (DESIGN.md §8).
///
/// Edits are committed through PhotoKit's content-editing flow, which keeps the original
/// recoverable ("Revert" in Photos). Photos also store what was done to them (`SavedEdit`), so a
/// later edit or rotation starts from the original again and nothing is re-encoded twice.
final class LocalAssetEditor: @unchecked Sendable {
    static let adjustmentFormatIdentifier = "dev.biscuittin.rotate"
    static let adjustmentFormatVersion = "1"

    func applyRotation(asset: PHAsset, clockwise: Bool, rotator: any AssetRotator) async throws {
        let editing = try await beginEditing(asset)
        if var recipe = editing.recipe {
            recipe.rotate(clockwise: clockwise)
            try await apply(recipe, to: editing.asset, input: editing.input, startsFromOriginal: true)
            return
        }

        let input = editing.input
        let output = PHContentEditingOutput(contentEditingInput: input)
        if rotator.supportedKind == .video {
            output.adjustmentData = PHAdjustmentData(
                formatIdentifier: Self.adjustmentFormatIdentifier,
                formatVersion: Self.adjustmentFormatVersion,
                data: Data([clockwise ? 1 : 0]))
        } else {
            var recipe = EditRecipe()
            recipe.rotate(clockwise: clockwise)
            output.adjustmentData = try Self.adjustmentData(
                SavedEdit(recipe: recipe, startsFromOriginal: editing.startsFromOriginal))
        }

        if let livePhotoRotator = rotator as? LivePhotoRotator {
            // Live Photos are written through PhotoKit's own editing context, which keeps the
            // still and its paired video in step (D10).
            try await livePhotoRotator.applyLivePhotoRotation(input: input,
                                                              output: output,
                                                              clockwise: clockwise)
        } else {
            let (destination, renderedType) = renditionTarget(for: input, output: output)
            let producedURL = try await rotator.rotateLocal(input: input,
                                                            clockwise: clockwise,
                                                            outputType: renderedType)
            defer { try? FileManager.default.removeItem(at: producedURL) }
            try Self.moveOrCopy(from: producedURL, to: destination)
        }
        try await commit(output, to: asset)
    }

    // MARK: - Recipes (§13.5)

    struct Editing {
        let asset: PHAsset
        /// Holds the original when `recipe` is set, otherwise the photo as it looks now.
        let input: PHContentEditingInput
        /// The saved edit to continue from, if there is one that can be replayed.
        let recipe: EditRecipe?
        let startsFromOriginal: Bool
    }

    func beginEditing(_ asset: PHAsset) async throws -> Editing {
        // Fetched fresh: a cached object's `hasAdjustments` can predate the latest edit.
        let asset = PHAsset.fetchAssets(withLocalIdentifiers: [asset.localIdentifier], options: nil)
            .firstObject ?? asset
        let input = try await contentEditingInput(for: asset)
        let recipe = input.adjustmentData.flatMap(Self.replayableRecipe)
        return Editing(asset: asset, input: input, recipe: recipe,
                       startsFromOriginal: recipe != nil || !asset.hasAdjustments)
    }

    /// Makes `recipe`, applied to `input`, the photo's current version.
    func apply(_ recipe: EditRecipe, to asset: PHAsset, input: PHContentEditingInput,
               startsFromOriginal: Bool) async throws {
        if recipe.isIdentity {
            // Without a recipe the input is the photo as it already is.
            guard startsFromOriginal, asset.hasAdjustments else { return }
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest(for: asset).revertAssetContentToOriginal()
            }
            return
        }

        let output = PHContentEditingOutput(contentEditingInput: input)
        output.adjustmentData = try Self.adjustmentData(
            SavedEdit(recipe: recipe, startsFromOriginal: startsFromOriginal))

        if input.livePhoto != nil {
            guard let context = PHLivePhotoEditingContext(livePhotoEditingInput: input) else {
                throw RotationError.missingImageSource
            }
            context.frameProcessor = { frame, _ in EditRenderer.apply(recipe, to: frame.image) }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                context.saveLivePhoto(to: output) { success, error in
                    if success { continuation.resume() }
                    else { continuation.resume(throwing: error ?? RotationError.renderFailed) }
                }
            }
        } else {
            guard let source = input.fullSizeImageURL else { throw RotationError.missingImageSource }
            let (destination, type) = renditionTarget(for: input, output: output)
            // Detached: rendering a large photo must not hold up the caller's actor.
            let produced = try await Task.detached(priority: .userInitiated) {
                try EditRenderer.write(recipe, source: source, type: type, keepsIdentity: true)
            }.value
            defer { try? FileManager.default.removeItem(at: produced) }
            try Self.moveOrCopy(from: produced, to: destination)
        }
        try await commit(output, to: asset)
    }

    private func commit(_ output: PHContentEditingOutput, to asset: PHAsset) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetChangeRequest(for: asset)
            request.contentEditingOutput = output
        }
    }

    private static func adjustmentData(_ edit: SavedEdit) throws -> PHAdjustmentData {
        PHAdjustmentData(formatIdentifier: SavedEdit.formatIdentifier,
                         formatVersion: SavedEdit.formatVersion,
                         data: try JSONEncoder().encode(edit))
    }

    private static func replayableRecipe(_ data: PHAdjustmentData) -> EditRecipe? {
        SavedEdit.decode(formatIdentifier: data.formatIdentifier, formatVersion: data.formatVersion,
                         data: data.data)
            .flatMap { $0.startsFromOriginal ? $0.recipe : nil }
    }

    /// Moves `source` to `destination` without loading the file into RAM, falling back to a
    /// streaming copy if the two URLs live on different volumes.
    static func moveOrCopy(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        try? fm.removeItem(at: destination)
        do {
            try fm.moveItem(at: source, to: destination)
        } catch {
            try fm.copyItem(at: source, to: destination)
        }
    }

    /// Chooses where and in what container to write the edited rendition.
    ///
    /// `renderedContentURL` is only the *default* format — for a HEIC original iOS defaults to
    /// JPEG, which would silently inflate every rotated photo. Since iOS 17 the output can be
    /// asked for a specific container via `renderedContentURL(for:)`, so the original's own
    /// format is preferred whenever `supportedRenderedContentTypes` allows it, and the default
    /// is used only as a fallback.
    private func renditionTarget(for input: PHContentEditingInput,
                                 output: PHContentEditingOutput) -> (url: URL, type: UTType) {
        let fallbackType = output.defaultRenderedContentType
            ?? UTType(filenameExtension: output.renderedContentURL.pathExtension.lowercased())
            ?? .jpeg

        guard let sourceType = input.uniformTypeIdentifier.flatMap(UTType.init),
              sourceType != fallbackType,
              output.supportedRenderedContentTypes.contains(sourceType) else {
            return (output.renderedContentURL, fallbackType)
        }

        do {
            return (try output.renderedContentURL(for: sourceType), sourceType)
        } catch {
            // The type is advertised as supported but refused; the default always works.
            Log.device("ui", "rendition \(sourceType.identifier) refused: \(error)")
            return (output.renderedContentURL, fallbackType)
        }
    }

    /// Requests an editing session.
    ///
    /// PhotoKit hands over the untouched original only for an edit this app can replay in full.
    /// For any other edit it hands over the photo as it looks now, so new changes go on top.
    private func contentEditingInput(for asset: PHAsset) async throws -> PHContentEditingInput {
        let box = CancellableRequestBox<PHContentEditingInputRequestID>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let options = PHContentEditingInputRequestOptions()
                options.isNetworkAccessAllowed = true
                options.canHandleAdjustmentData = { Self.replayableRecipe($0) != nil }
                let requestID = asset.requestContentEditingInput(with: options) { input, info in
                    if let input {
                        continuation.resume(returning: input)
                    } else {
                        let cancelled = (info[PHContentEditingInputCancelledKey] as? Bool) ?? false
                        continuation.resume(throwing: cancelled
                                            ? CancellationError() as Error
                                            : RotationError.assetUnavailable)
                    }
                }
                box.store(requestID) { asset.cancelContentEditingInputRequest($0) }
            }
        } onCancel: {
            box.cancel { asset.cancelContentEditingInputRequest($0) }
        }
    }

    /// Deletes assets in a single change request, so the system shows one confirmation for the
    /// whole batch rather than one per asset (D11).
    func delete(assets: [PHAsset]) async throws {
        guard !assets.isEmpty else { return }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.deleteAssets(assets as NSArray)
        }
    }
}
