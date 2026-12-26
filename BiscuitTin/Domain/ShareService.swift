import Foundation
import Photos

/// Resolves assets to items a `UIActivityViewController` can share (requirement 6, share button).
///
/// A local asset is exported to a temp file via `LocalAssetExporter` — the same streaming export
/// already proven for uploads — and handed over as `NSItemProvider(contentsOf:)`. Two earlier
/// attempts both failed:
///  * A raw `PHAsset` looked reasonable but isn't `NSItemProviderWriting`; every real share
///    target declined it, leaving only Quick Note, which accepts any object at all.
///  * Writing the resource's bytes through a lazy `registerFileRepresentation` loadHandler got
///    real targets to show up, but on a write failure it still handed back the (empty)
///    destination URL — so every target received a blank file with the error silently lost
///    inside `NSItemProvider`'s own machinery.
/// Reusing the exporter fixes both: the file is fully written *before* the item provider is ever
/// constructed, so a failure throws instead of producing a blank share, and
/// `LocalAssetExporter.primaryResource` already resolves to the edited rendition when one exists
/// (this app's own rotation, in particular), not the pre-edit original.
///
/// A Live Photo is shared as a pair where the destination can take one (`LivePhotoShareItem`),
/// built from the exported or downloaded files of its two halves.
///
/// A remote-only image fetches the full-resolution rendition and shares the decoded `UIImage`
/// instead — a concrete image type every share target already understands. Remote-only video
/// isn't shareable yet. Playback streams it, but sharing needs the whole file, and
/// `ImmichClient.originalData` holds an original in memory, which a multi-gigabyte video
/// cannot afford. It needs a download to disk first.
actor ShareService {
    enum ShareError: Error, LocalizedError {
        case remoteVideoUnsupported
        case unresolvable

        var errorDescription: String? {
            switch self {
            case .remoteVideoUnsupported: "This video hasn’t been downloaded yet, so it can’t be shared."
            case .unresolvable: "Couldn’t find that item."
            }
        }
    }

    private let timelineStore: TimelineStore
    private let resolver: PHAssetResolver
    private let remoteImages: RemoteImageFetching
    private let exporter: LocalAssetExporter
    private let remoteLibrary: RemoteLibraryService?

    init(timelineStore: TimelineStore,
        resolver: PHAssetResolver,
        remoteImages: RemoteImageFetching,
        exporter: LocalAssetExporter,
        remoteLibrary: RemoteLibraryService? = nil) {
        self.timelineStore = timelineStore
        self.resolver = resolver
        self.remoteImages = remoteImages
        self.exporter = exporter
        self.remoteLibrary = remoteLibrary
    }

    /// Best-effort, mirroring `ActionOutcome`'s partial-success shape used by rotate and delete:
    /// one unresolvable item in a multi-select share should not block the rest.
    func activityItems(for ids: [AssetID]) async -> (items: [Any], failures: [(id: AssetID, error: Error)]) {
        let resolved = await timelineStore.fullyResolvedAssets(for: ids)
        var assetsToShare = [Asset]()
        var missingFailures = [(id: AssetID, error: Error)]()
        assetsToShare.reserveCapacity(ids.count)

        for id in ids {
            if let asset = resolved[id] {
                assetsToShare.append(asset)
            } else {
                missingFailures.append((id, ShareError.unresolvable))
            }
        }

        let result = await activityItems(for: assetsToShare)
        return (result.items, missingFailures + result.failures)
    }

    /// For assets resolved by the caller — a partner's (§22), which the timeline does not hold.
    func activityItems(for assets: [Asset]) async -> (items: [Any], failures: [(id: AssetID, error: Error)]) {
        var items = [Any]()
        var failures = [(id: AssetID, error: Error)]()

        for asset in assets {
            do {
                items.append(try await activityItem(for: asset))
            } catch {
                failures.append((asset.id, error))
            }
        }
        return (items, failures)
    }

    private func activityItem(for asset: Asset) async throws -> Any {
        if asset.stub.kind == .livePhoto {
            do {
                return try await livePhotoItem(for: asset)
            } catch where !(error is CancellationError) {
                // The still by itself is better than nothing.
                Log.device("ui", "Live Photo \(asset.id.raw) can't be shared as a pair: \(error)")
            }
        }
        if let localIdentifier = asset.localIdentifier, let phAsset = resolver.resolve(localIdentifier) {
            return try await shareProvider(for: phAsset)
        }

        guard let immichID = asset.immichID else { throw ShareError.unresolvable }
        guard asset.stub.kind != .video else { throw ShareError.remoteVideoUnsupported }
        return try await remoteImages.image(immichID: immichID, variant: .fullResolution)
    }

    private func livePhotoItem(for asset: Asset) async throws -> LivePhotoShareItem {
        let still: (url: URL, filename: String)
        let motion: (url: URL, filename: String)
        if let localIdentifier = asset.localIdentifier, let phAsset = resolver.resolve(localIdentifier) {
            let stillExport = try await exporter.export(asset: phAsset)
            let motionExport = try await exporter.exportMotion(asset: phAsset)
            still = (stillExport.fileURL, stillExport.filename)
            motion = (motionExport.fileURL, motionExport.filename)
        } else {
            guard let remoteLibrary, let immichID = asset.immichID,
                  let videoID = try await remoteLibrary.livePhotoVideoID(for: immichID) else {
                throw ShareError.unresolvable
            }
            let stillFile = try await remoteLibrary.downloadOriginal(immichID: immichID)
            let motionFile = try await remoteLibrary.downloadOriginal(immichID: videoID)
            still = (stillFile.fileURL, stillFile.filename)
            motion = (motionFile.fileURL, motionFile.filename)
        }
        let stillURL = try Self.stageShareFile(from: still.url, filename: still.filename).fileURL
        let motionURL = try Self.stageShareFile(from: motion.url, filename: motion.filename).fileURL
        do {
            return LivePhotoShareItem(livePhoto: try await Self.livePhoto(still: stillURL, motion: motionURL),
                                      stillURL: stillURL)
        } catch {
            for url in [stillURL, motionURL] {
                try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
            }
            throw error
        }
    }

    /// Fails when the files do not carry matching Apple content identifiers, as an Android
    /// motion photo's do not.
    static func livePhoto(still: URL, motion: URL) async throws -> PHLivePhoto {
        try await withCheckedThrowingContinuation { continuation in
            var isFinished = false   // the handler always runs on the main queue
            PHLivePhoto.request(withResourceFileURLs: [still, motion], placeholderImage: nil,
                                targetSize: .zero, contentMode: .aspectFit) { livePhoto, info in
                let isDegraded = (info[PHLivePhotoInfoIsDegradedKey] as? Bool) ?? false
                let error = info[PHLivePhotoInfoErrorKey] as? Error
                guard !isFinished, error != nil || !isDegraded else { return }
                isFinished = true
                if let livePhoto, error == nil {
                    continuation.resume(returning: livePhoto)
                } else {
                    continuation.resume(throwing: error ?? ShareError.unresolvable)
                }
            }
        }
    }

    /// Moves `exportedURL` into a unique subdirectory under `temporaryDirectory` preserving
    /// `filename`, so multi-select shares with colliding names never overwrite each other.
    static func stageShareFile(from exportedURL: URL, filename: String) throws -> (directory: URL, fileURL: URL) {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory
            .appendingPathComponent("share-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let safeFilename = (filename as NSString).lastPathComponent
        let destination = directory.appendingPathComponent(safeFilename.isEmpty ? "item" : safeFilename)
        do {
            try fm.moveItem(at: exportedURL, to: destination)
        } catch {
            try? fm.removeItem(at: exportedURL)
            try? fm.removeItem(at: directory)
            throw error
        }
        return (directory, destination)
    }

    private func shareProvider(for phAsset: PHAsset) async throws -> NSItemProvider {
        let export = try await exporter.export(asset: phAsset)

        // The exporter names its temp file for upload bookkeeping ("upload-<uuid>-<name>"); a
        // share target that surfaces the filename (Mail, Files, AirDrop) should see the real one.
        let staged = try Self.stageShareFile(from: export.fileURL, filename: export.filename)

        guard let provider = NSItemProvider(contentsOf: staged.fileURL) else {
            try? FileManager.default.removeItem(at: staged.directory)
            throw ShareError.unresolvable
        }
        return provider
    }
}
