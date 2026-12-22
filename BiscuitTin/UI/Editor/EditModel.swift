import SwiftUI
import UIKit

/// State of the Edit screen (§13.5): the photo, and the edit in progress on it.
@MainActor
final class EditModel: ObservableObject {
    enum Tool: String, CaseIterable, Identifiable {
        case exposure, highlights, shadows, contrast, saturation, warmth, tint

        var id: String { rawValue }
        var title: String { rawValue.capitalized }

        var symbol: String {
            switch self {
            case .exposure: "plusminus.circle"
            case .highlights: "circle.lefthalf.filled"
            case .shadows: "circle.righthalf.filled"
            case .contrast: "circle.lefthalf.striped.horizontal"
            case .saturation: "drop.halffull"
            case .warmth: "thermometer.medium"
            case .tint: "paintpalette"
            }
        }

        var keyPath: WritableKeyPath<ColorAdjustments, Int> {
            switch self {
            case .exposure: \.exposure
            case .highlights: \.highlights
            case .shadows: \.shadows
            case .contrast: \.contrast
            case .saturation: \.saturation
            case .warmth: \.warmth
            case .tint: \.tint
            }
        }
    }

    @Published private(set) var recipe = EditRecipe()
    @Published private(set) var isLoaded = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var aspect = CropAspect.free
    @Published private(set) var isPortrait: Bool
    @Published var tool = Tool.exposure
    @Published private(set) var isAutomatic = false

    /// The recipe the photo opened with.
    private(set) var savedRecipe = EditRecipe()
    private(set) var session: EditSession?
    private(set) var copyRenderer: ImageCopyRenderer?
    private(set) var preview: EditPreviewRenderer?

    /// Fires when crop, straighten or orientation changed other than by dragging the crop.
    var onGeometryChange: ((_ animated: Bool) -> Void)?
    var onAdjustmentsChange: (() -> Void)?

    /// The crop as it was before straightening made it smaller, so turning the dial back brings
    /// it back.
    private var uprightCrop = CropArea.full
    /// The crop as the user last left it by hand. Every shape is fitted to this one, so trying
    /// several in a row doesn't shrink the crop a little each time.
    private var freeCrop = CropArea.full
    private var beforeAutomatic = ColorAdjustments()
    private let stub: AssetStub
    private let edits: PhotoEditService
    private let isReadOnly: Bool

    /// Long edge of the image the live previews work on.
    private static let previewLongEdge = 2560
    private var previewLongEdge = EditModel.previewLongEdge

    init(stub: AssetStub, edits: PhotoEditService, isReadOnly: Bool) {
        self.stub = stub
        self.edits = edits
        self.isReadOnly = isReadOnly
        isPortrait = stub.pixelHeight > stub.pixelWidth
    }

    /// Known from the timeline before the file has been fetched.
    var sourceSize: CGSize {
        session?.source.pixelSize
            ?? CGSize(width: max(1, Int(stub.pixelWidth)), height: max(1, Int(stub.pixelHeight)))
    }

    private var turnedSize: CGSize { recipe.turnedSize(of: sourceSize) }
    var hasChanges: Bool { recipe != savedRecipe }

    // MARK: - Loading and saving

    func load(_ asset: @escaping () async -> Asset?) async {
        do {
            guard let asset = await asset() else { throw CopyError.unavailable }
            let session = try await edits.open(asset, readOnly: isReadOnly)
            let renderer = ImageCopyRenderer(source: session.source)
            let working = try await renderer.workingImage(longEdge: Self.previewLongEdge)
            try Task.checkCancellation()
            self.session = session
            copyRenderer = renderer
            preview = EditPreviewRenderer(image: working)
            savedRecipe = session.recipe
            recipe = session.recipe
            uprightCrop = recipe.crop
            freeCrop = recipe.crop
            let shown = recipe.outputSize(for: sourceSize)
            isPortrait = shown.height > shown.width
            isLoaded = true
        } catch is CancellationError {
            return
        } catch {
            errorMessage = error.userMessage
        }
    }

    /// A small crop leaves few of the preview's pixels, so it is made again from a larger version
    /// of the photo.
    ///
    /// - Returns: whether the previews have changed.
    func sharpenPreview() async -> Bool {
        guard let session, let copyRenderer, let preview else { return false }
        let kept = max(recipe.crop.width, recipe.crop.height)
        let source = Int(max(session.source.pixelSize.width, session.source.pixelSize.height))
        let wanted = min(source, 6000, Int(Double(Self.previewLongEdge) / max(kept, 0.01)))
        guard Double(wanted) > Double(previewLongEdge) * 1.3,
              let image = try? await copyRenderer.workingImage(longEdge: wanted) else { return false }
        previewLongEdge = wanted
        await preview.use(image)
        return true
    }

    func save() async throws {
        guard let session else { throw CopyError.unavailable }
        try await edits.save(recipe, in: session)
    }

    // MARK: - Crop

    /// Width ÷ height the crop has to keep, or nil when it is free.
    var lockedRatio: Double? { aspect.ratio(turnedSize: turnedSize, portrait: isPortrait) }

    func setCrop(_ crop: CropArea) {
        recipe.crop = crop
        uprightCrop = crop
        freeCrop = crop
    }

    func setStraighten(_ degrees: Double) {
        guard degrees != recipe.straighten else { return }
        recipe.straighten = degrees
        recipe.crop = uprightCrop.constrained(angle: degrees, in: turnedSize)
        onGeometryChange?(false)
    }

    func rotate(clockwise: Bool) {
        changeOrientation { $0.rotate(clockwise: clockwise) }
        isPortrait.toggle()
        onGeometryChange?(true)
    }

    func flip() {
        changeOrientation { $0.flip() }
        onGeometryChange?(true)
    }

    private func changeOrientation(_ change: (inout EditRecipe) -> Void) {
        func changed(_ crop: CropArea) -> CropArea {
            var copy = recipe
            copy.crop = crop
            change(&copy)
            return copy.crop
        }
        uprightCrop = changed(uprightCrop)
        freeCrop = changed(freeCrop)
        change(&recipe)
    }

    func setAspect(_ aspect: CropAspect) {
        self.aspect = aspect
        applyAspect()
    }

    func setPortrait(_ portrait: Bool) {
        isPortrait = portrait
        applyAspect()
    }

    private func applyAspect() {
        guard let ratio = lockedRatio else { return }
        uprightCrop = freeCrop.reshaped(to: ratio, angle: 0, in: turnedSize)
        recipe.crop = uprightCrop.constrained(angle: recipe.straighten, in: turnedSize)
        onGeometryChange?(true)
    }

    func resetGeometry() {
        recipe.resetGeometry()
        uprightCrop = .full
        freeCrop = .full
        aspect = .free
        isPortrait = sourceSize.height > sourceSize.width
        onGeometryChange?(true)
    }

    // MARK: - Adjust

    func setAdjustment(_ value: Int) {
        guard recipe.adjustments[keyPath: tool.keyPath] != value else { return }
        recipe.adjustments[keyPath: tool.keyPath] = value
        isAutomatic = false
        onAdjustmentsChange?()
    }

    func resetAdjustments() {
        recipe.adjustments = ColorAdjustments()
        isAutomatic = false
        onAdjustmentsChange?()
    }

    /// Turns Auto on, or off again, which brings back the values from before.
    func toggleAutomatic() {
        if isAutomatic {
            recipe.adjustments = beforeAutomatic
            isAutomatic = false
            onAdjustmentsChange?()
            return
        }
        guard let preview else { return }
        Task {
            guard let suggestion = try? await preview.automaticAdjustments(for: recipe) else { return }
            beforeAutomatic = recipe.adjustments
            recipe.adjustments = suggestion
            isAutomatic = true
            onAdjustmentsChange?()
        }
    }
}

/// Renders what the Crop and Adjust tabs show, away from the main thread.
actor EditPreviewRenderer {
    private var image: CGImage
    /// The photo cropped but not adjusted. Adjusting re-renders many times over the same crop.
    private var cropped: (recipe: EditRecipe, image: CGImage)?

    init(image: CGImage) { self.image = image }

    /// Swaps in more pixels of the same photo.
    func use(_ image: CGImage) {
        self.image = image
        cropped = nil
    }

    /// The whole photo with only its colours changed, for cropping.
    func uncropped(_ recipe: EditRecipe) throws -> UIImage {
        UIImage(cgImage: try EditRenderer.render(EditRecipe(adjustments: recipe.adjustments), image: image))
    }

    func edited(_ recipe: EditRecipe) throws -> UIImage {
        let base = try croppedImage(recipe)
        return UIImage(cgImage: try EditRenderer.render(EditRecipe(adjustments: recipe.adjustments), image: base))
    }

    func unadjusted(_ recipe: EditRecipe) throws -> UIImage {
        UIImage(cgImage: try croppedImage(recipe))
    }

    func automaticAdjustments(for recipe: EditRecipe) throws -> ColorAdjustments {
        try EditRenderer.automaticAdjustments(for: croppedImage(recipe), recipe: EditRecipe())
    }

    private func croppedImage(_ recipe: EditRecipe) throws -> CGImage {
        var geometry = recipe
        geometry.adjustments = ColorAdjustments()
        if let cropped, cropped.recipe == geometry { return cropped.image }
        let result = try EditRenderer.render(geometry, image: image)
        cropped = (geometry, result)
        return result
    }
}
