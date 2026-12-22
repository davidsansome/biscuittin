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

    /// The resource that represents the asset itself — the edited version when one exists, so
    /// the server receives what the user sees.
    static func primaryResource(for asset: PHAsset) -> PHAssetResource? {
        let resources = PHAssetResource.assetResources(for: asset)
        let preferred: [PHAssetResourceType] = asset.mediaType == .video
            ? [.fullSizeVideo, .video]
            : [.fullSizePhoto, .photo]
        for type in preferred {
            if let match = resources.first(where: { $0.type == type }) { return match }
        }
        return resources.first
    }

    /// A Live Photo's video, the edited version when one exists. Nil for anything else.
    static func motionResource(for asset: PHAsset) -> PHAssetResource? {
        guard asset.mediaSubtypes.contains(.photoLive) else { return nil }
        let resources = PHAssetResource.assetResources(for: asset)
        return resources.first { $0.type == .fullSizePairedVideo }
            ?? resources.first { $0.type == .pairedVideo }
    }

    static func estimatedByteCount(for asset: PHAsset) -> Int64 {
        [primaryResource(for: asset), motionResource(for: asset)]
            .compactMap { $0?.value(forKey: "fileSize") as? Int64 }
            .reduce(0, +)
    }
}
