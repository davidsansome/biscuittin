import Foundation
import Photos
import CryptoKit

/// Exports a PhotoKit original to a temp file, computing its SHA-1 on the way (DESIGN.md §8).
///
/// Streams in chunks rather than loading the resource: originals are routinely multi-gigabyte
/// videos, and the checksum has to be computed for every asset before upload (D12).
final class LocalAssetExporter: @unchecked Sendable {

    struct Export {
        let fileURL: URL
        let sha1Hex: String
        let filename: String
        let createdAt: Date
        let modifiedAt: Date
        let byteCount: Int64
    }

    enum ExportError: LocalizedError {
        case noResource
        case unavailable

        var errorDescription: String? {
            switch self {
            case .noResource: return "This item has no original file."
            case .unavailable: return "The original couldn’t be downloaded."
            }
        }
    }

    /// Immich identifies assets by SHA-1 of the original bytes, so this must hash exactly what
    /// gets uploaded.
    func export(asset: PHAsset) async throws -> Export {
        guard let resource = Self.primaryResource(for: asset) else { throw ExportError.noResource }
        return try await export(resource, of: asset, filename: resource.originalFilename)
    }

    /// The video half of a Live Photo, named after its still as the pair is on a camera roll.
    func exportMotion(asset: PHAsset) async throws -> Export {
        guard let resource = Self.motionResource(for: asset) else { throw ExportError.noResource }
        return try await export(resource, of: asset, filename: Self.motionFilename(
            still: Self.primaryResource(for: asset)?.originalFilename, motion: resource.originalFilename))
    }

    static func motionFilename(still: String?, motion: String) -> String {
        guard let still, !still.isEmpty else { return motion }
        let ext = (motion as NSString).pathExtension
        return (still as NSString).deletingPathExtension + "." + (ext.isEmpty ? "mov" : ext)
    }

    private func export(_ resource: PHAssetResource, of asset: PHAsset, filename: String) async throws -> Export {
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("upload-\(UUID().uuidString)-\(filename)")

        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true   // fetch iCloud originals

        var hasher = Insecure.SHA1()
        var byteCount: Int64 = 0

        FileManager.default.createFile(atPath: destination.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: destination) else {
            try? FileManager.default.removeItem(at: destination)
            throw ExportError.unavailable
        }

        let box = CancellableRequestBox<PHAssetResourceDataRequestID>()
        let writeErrorLock = NSLock()
        var writeError: Error?

        do {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    let requestID = PHAssetResourceManager.default().requestData(
                        for: resource,
                        options: options,
                        dataReceivedHandler: { chunk in
                            writeErrorLock.lock()
                            let alreadyFailed = writeError != nil
                            writeErrorLock.unlock()
                            guard !alreadyFailed else { return }

                            do {
                                try handle.write(contentsOf: chunk)
                                hasher.update(data: chunk)
                                byteCount += Int64(chunk.count)
                            } catch {
                                writeErrorLock.lock()
                                if writeError == nil { writeError = error }
                                writeErrorLock.unlock()
                                box.cancel { PHAssetResourceManager.default().cancelDataRequest($0) }
                            }
                        },
                        completionHandler: { error in
                            writeErrorLock.lock()
                            let capturedWriteError = writeError
                            writeErrorLock.unlock()
                            if let capturedWriteError {
                                continuation.resume(throwing: capturedWriteError)
                            } else if let error {
                                continuation.resume(throwing: error)
                            } else {
                                continuation.resume()
                            }
                        })
                    box.store(requestID) { PHAssetResourceManager.default().cancelDataRequest($0) }
                }
            } onCancel: {
                box.cancel { PHAssetResourceManager.default().cancelDataRequest($0) }
            }
            try handle.close()
        } catch {
            try? handle.close()
            try? FileManager.default.removeItem(at: destination)
            throw error
        }

        let digest = hasher.finalize()
        return Export(fileURL: destination,
                      sha1Hex: digest.map { String(format: "%02x", $0) }.joined(),
                      filename: filename,
                      createdAt: asset.creationDate ?? Date(),
                      modifiedAt: asset.modificationDate ?? asset.creationDate ?? Date(),
                      byteCount: byteCount)
    }

    /// Computes only the checksum, without keeping the bytes. Used to dedupe against the
    /// server before deciding to upload anything (D12 step 3).
    func checksum(asset: PHAsset) async throws -> String {
        guard let resource = Self.primaryResource(for: asset) else { throw ExportError.noResource }

        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        var hasher = Insecure.SHA1()
        let box = CancellableRequestBox<PHAssetResourceDataRequestID>()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let requestID = PHAssetResourceManager.default().requestData(
                    for: resource,
                    options: options,
                    dataReceivedHandler: { hasher.update(data: $0) },
                    completionHandler: { error in
                        if let error { continuation.resume(throwing: error) }
                        else { continuation.resume() }
                    })
                box.store(requestID) { PHAssetResourceManager.default().cancelDataRequest($0) }
            }
        } onCancel: {
            box.cancel { PHAssetResourceManager.default().cancelDataRequest($0) }
        }

        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Whether deleting this asset would lose a file that backup never sends. Backup sends one
    /// still or video, plus a Live Photo's video, so the RAW half of a RAW+JPEG pair and the
    /// original behind an edit exist only on this device (and in iCloud).
    static func hasFilesBackupLeavesBehind(_ asset: PHAsset) -> Bool {
        // A burst's representative stands for photos the library does not list.
        if asset.representsBurst { return true }
        return hasFilesBackupLeavesBehind(PHAssetResource.assetResources(for: asset).map(\.type),
                                          kind: MediaKind(asset))
    }

    /// Adjustment data counts: a slow-motion video keeps its slow section nowhere else.
    static func hasFilesBackupLeavesBehind(_ types: [PHAssetResourceType], kind: MediaKind) -> Bool {
        // PhotoKit could not say.
        guard !types.isEmpty else { return true }
        var sent = Set<PHAssetResourceType>()
        if let primary = primaryType(among: types, isVideo: kind == .video) { sent.insert(primary) }
        // With Live turned off the photo keeps its video, but backup treats it as a still.
        if kind == .livePhoto, let motion = motionType(among: types) { sent.insert(motion) }
        return types.count > sent.count
    }

    private static func primaryType(among types: [PHAssetResourceType], isVideo: Bool) -> PHAssetResourceType? {
        let preferred: [PHAssetResourceType] = isVideo ? [.fullSizeVideo, .video] : [.fullSizePhoto, .photo]
        return preferred.first(where: types.contains) ?? types.first { $0 != .adjustmentData }
    }

    private static func motionType(among types: [PHAssetResourceType]) -> PHAssetResourceType? {
        [.fullSizePairedVideo, .pairedVideo].first(where: types.contains)
    }

    /// The resource that represents the asset itself — the edited version when one exists, so
    /// the server receives what the user sees.
    static func primaryResource(for asset: PHAsset) -> PHAssetResource? {
        let resources = PHAssetResource.assetResources(for: asset)
        let type = primaryType(among: resources.map(\.type), isVideo: asset.mediaType == .video)
        return resources.first { $0.type == type }
    }

    /// A Live Photo's video, the edited version when one exists. Nil for anything else.
    static func motionResource(for asset: PHAsset) -> PHAssetResource? {
        guard asset.mediaSubtypes.contains(.photoLive) else { return nil }
        let resources = PHAssetResource.assetResources(for: asset)
        guard let type = motionType(among: resources.map(\.type)) else { return nil }
        return resources.first { $0.type == type }
    }

    static func estimatedByteCount(for asset: PHAsset) -> Int64 {
        [primaryResource(for: asset), motionResource(for: asset)]
            .compactMap { $0?.value(forKey: "fileSize") as? Int64 }
            .reduce(0, +)
    }
}
