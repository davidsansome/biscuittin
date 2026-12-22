import CoreLocation
import SwiftUI

/// State of the Resize tab (§13.5): what was asked for, and the finished copy it produced.
@MainActor
final class ResizeModel: ObservableObject {
    @Published var settings: CopySettings {
        didSet {
            guard settings != oldValue else { return }
            appSettings.copySettings = settings
            requestRender()
        }
    }
    @Published private(set) var source: CopySource?
    /// The latest finished copy. While `isRendering` it can lag behind `settings`.
    @Published private(set) var copy: RenderedCopy?
    @Published private(set) var isRendering = true
    @Published private(set) var errorMessage: String?

    private let stub: AssetStub
    private let copies: PhotoCopyService
    private let appSettings: AppSettings
    /// The crop and adjustments copies are made with, saved to the photo or not.
    private var edit = EditRecipe()
    private var renderer: ImageCopyRenderer?
    private var renderLoop: Task<Void, Never>?
    private var requested = 0

    init(stub: AssetStub, copies: PhotoCopyService, appSettings: AppSettings) {
        self.stub = stub
        self.copies = copies
        self.appSettings = appSettings
        self.settings = appSettings.copySettings
    }

    /// Known from the timeline before the file has been fetched, so the controls start out
    /// complete rather than filling in.
    var sourceSize: CGSize {
        source.map { edit.outputSize(for: $0.pixelSize) }
            ?? CGSize(width: Int(stub.pixelWidth), height: Int(stub.pixelHeight))
    }

    var isEdited: Bool { !edit.isIdentity }

    var requestedSize: CGSize { CopySize.fitting(sourceSize, longEdge: settings.longEdge) }

    /// Applies sizes typed as text; ignores input that isn't a size.
    func setSize(width: String, height: String) {
        guard let edge = CopySize.longEdge(fittingWidth: Int(width), height: Int(height),
                                           source: sourceSize) else { return }
        settings.longEdge = edge
    }

    /// Reads the number the way the user's own keyboard writes it, with a comma where used.
    func setLimit(megabytes text: String) {
        guard let megabytes = try? Double(text, format: .number), megabytes > 0 else { return }
        settings.byteLimit = max(1_000, Int(min(megabytes, 1_000) * 1_000_000))
    }

    /// Starts making copies of `source` as changed by `edit`, or takes up a newer edit.
    func show(_ edit: EditRecipe, source: CopySource, renderer: ImageCopyRenderer) {
        guard self.source == nil || edit != self.edit else { return }
        self.edit = edit
        self.source = source
        self.renderer = renderer
        copy = nil
        requestRender()
    }

    func fail(_ message: String) {
        isRendering = false
        errorMessage = message
    }

    /// Renders one at a time and always finishes with the newest settings. Unlike a debounce
    /// this keeps the preview moving during a slider drag, as fast as the device can encode.
    private func requestRender() {
        requested += 1
        guard let renderer, renderLoop == nil else { return }
        isRendering = true
        renderLoop = Task { [weak self] in
            var finished = -1
            while let self, finished != self.requested, !Task.isCancelled {
                finished = self.requested
                do {
                    let copy = try await renderer.render(self.settings, edit: self.edit)
                    self.copy = copy
                    self.errorMessage = nil
                } catch {
                    self.copy = nil
                    self.errorMessage = error.userMessage
                }
            }
            self?.renderLoop = nil
            self?.isRendering = false
        }
    }

    /// The copy for the settings on screen, waiting for it if it is still being made.
    func finishedCopy() async throws -> RenderedCopy {
        await renderLoop?.value
        guard let copy else { throw CopyError.encodingFailed }
        return copy
    }

    func uncompressedPreview() async -> UIImage? {
        try? await renderer?.uncompressedPreview(edit: edit)
    }

    // MARK: - Output

    /// Writes the copy where a share target can read it. Left for iOS to clear, because some
    /// targets go on reading after the share sheet reports that it has finished.
    func fileForSharing() async throws -> URL {
        let copy = try await finishedCopy()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("share-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(filename(for: copy))
        try copy.data.write(to: url)
        return url
    }

    func saveCopy() async throws {
        let copy = try await finishedCopy()
        let coordinate = source?.hasLocation == true && !settings.removesLocation ? stub.coordinate : nil
        try await copies.saveToLibrary(
            copy,
            filename: filename(for: copy),
            captureDate: stub.captureDate,
            location: coordinate.map { CLLocation(latitude: $0.latitude, longitude: $0.longitude) })
    }

    private func filename(for copy: RenderedCopy) -> String {
        PhotoCopyService.filename(for: source?.filename ?? "", size: copy.pixelSize, format: copy.format)
    }
}
