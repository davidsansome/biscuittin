import Foundation
import Photos

/// Raised when one facet succeeded and another did not, so the UI can say what actually
/// happened rather than reporting a blanket failure (§11).
enum PartialRotationError: LocalizedError {
    case serverCopyNotRotated(underlying: Error)

    var errorDescription: String? {
        switch self {
        case .serverCopyNotRotated:
            return "Rotated on this \(DeviceName.current), but the copy on Immich couldn’t be updated."
        }
    }
}

/// Photos Free Up Space left alone after asking the server about them.
struct MissingFromServerError: LocalizedError {
    let count: Int

    var errorDescription: String? {
        count == 1
            ? "1 item was kept because Immich no longer has it."
            : "\(count) items were kept because Immich no longer has them."
    }
}

/// Result of a batch action, reported per asset so partial failures stay visible (§11).
struct ActionOutcome {
    var succeeded: [AssetID] = []
    var failures: [(id: AssetID, error: Error)] = []
    /// Rotate only: kinds with no registered rotator yet (D10).
    var skippedUnsupported: [AssetID] = []
    /// Rotate only: the local copy was rotated but the server copy was not. These are also in
    /// `failures`, so the toast still reports them, but what is on screen did change.
    var partiallySucceeded: [AssetID] = []

    var isCompleteSuccess: Bool { failures.isEmpty && skippedUnsupported.isEmpty }
    var firstError: Error? { failures.first?.error }
}

/// What a delete would actually do, so the UI can pick the right confirmation copy (D11).
struct DeletePlan {
    var localOnly: [AssetID] = []
    var remoteOnly: [AssetID] = []
    var both: [AssetID] = []

    var total: Int { localOnly.count + remoteOnly.count + both.count }
    /// Purely local deletions rely on the system's own confirmation sheet; anything touching
    /// the server gets an in-app confirmation first.
    var needsInAppConfirmation: Bool { !remoteOnly.isEmpty || !both.isEmpty }
}

/// What "Free Up Space" would remove (D18).
struct FreeUpSpacePlan {
    var localIdentifiers: [String] = []
    var reclaimableBytes: Int64 = 0

    var count: Int { localIdentifiers.count }
    var isEmpty: Bool { localIdentifiers.isEmpty }

    static func isFullyBackedUp(_ kind: MediaKind, hasServerMotion: Bool) -> Bool {
        kind != .livePhoto || hasServerMotion
    }

    /// Whether a photo is still what the server was sent. PhotoKit also moves the modification
    /// date for changes such as favouriting; those wait for the next library scan to settle them.
    static func isUnchanged(modified: Date?, sinceBackup backedUp: Date) -> Bool {
        guard let modified else { return false }
        return modified <= backedUp.addingTimeInterval(BackupQueue.modificationTolerance)
    }

    var formattedBytes: String {
        AssetMetadata.formattedFileSize(reclaimableBytes)
    }
}

/// Single entry point for rotate and delete, used by both the viewer toolbar and the grid's
/// multi-select toolbar (DESIGN.md §11).
///
/// Operates on 1..n assets uniformly, dispatches rotation per `MediaKind`, and reports
/// per-asset outcomes so the UI can surface partial failure rather than a blanket error.
actor PhotoActionService {
    private let timelineStore: TimelineStore
    private let resolver: PHAssetResolver
    private let editor: LocalAssetEditor
    private let registry: RotatorRegistry
    private let imageLoader: ImageLoader

    /// Batch work runs a few at a time: enough to hide latency, not enough to contend with
    /// scrolling (§14 P6).
    private let maxConcurrency = 3

    private let remoteLibrary: RemoteLibraryService?
    /// Stops the uploads of these photos.
    private let cancelUploads: @Sendable ([String]) async -> Void

    init(timelineStore: TimelineStore,
         resolver: PHAssetResolver,
         editor: LocalAssetEditor,
         registry: RotatorRegistry = .v1,
         imageLoader: ImageLoader,
         remoteLibrary: RemoteLibraryService? = nil,
         cancelUploads: @escaping @Sendable ([String]) async -> Void = { _ in }) {
        self.timelineStore = timelineStore
        self.resolver = resolver
        self.editor = editor
        self.registry = registry
        self.imageLoader = imageLoader
        self.remoteLibrary = remoteLibrary
        self.cancelUploads = cancelUploads
    }

    nonisolated func canRotate(_ kind: MediaKind) -> Bool { registry.canRotate(kind) }

    // MARK: - Rotate (requirement 10)

    func rotate(ids: [AssetID], clockwise: Bool) async -> ActionOutcome {
        var outcome = ActionOutcome()
        var work: [(Asset, any AssetRotator)] = []
        let resolved = await timelineStore.fullyResolvedAssets(for: ids)

        for id in ids {
            // Must be the *fully resolved* asset: a photo held both on the device and the
            // server carries a `.local` id, so its Immich id only appears after a facet-link
            // lookup. Using the unresolved asset here silently rotated the local copy alone and
            // left the server's copy in the old orientation.
            guard let asset = resolved[id] else {
                outcome.failures.append((id, RotationError.assetUnavailable))
                continue
            }
            guard let rotator = registry.rotator(for: asset.stub.kind) else {
                outcome.skippedUnsupported.append(id)
                continue
            }
            work.append((asset, rotator))
        }

        guard !work.isEmpty else { return outcome }

        let results = await withTaskGroup(of: (AssetID, Error?).self) { group -> [(AssetID, Error?)] in
            var running = 0
            var index = 0
            var collected: [(AssetID, Error?)] = []

            func addNext() {
                guard index < work.count else { return }
                let (asset, rotator) = work[index]
                index += 1
                running += 1
                group.addTask { [weak self] in
                    guard let self else { return (asset.id, RotationError.assetUnavailable) }
                    do {
                        try await self.rotateOne(asset: asset, rotator: rotator, clockwise: clockwise)
                        return (asset.id, nil)
                    } catch {
                        return (asset.id, error)
                    }
                }
            }

            for _ in 0..<min(maxConcurrency, work.count) { addNext() }
            while running > 0, let result = await group.next() {
                running -= 1
                collected.append(result)
                addNext()
            }
            return collected
        }

        var localRotatedIDs: [AssetID] = []
        for (id, error) in results {
            if let error {
                outcome.failures.append((id, error))
                guard error is PartialRotationError else { continue }
                outcome.partiallySucceeded.append(id)
            } else {
                outcome.succeeded.append(id)
            }
            // Only local-backed stubs keep their AssetID across rotation. Remote-only rotation
            // replaces `oldID` with a new server asset via `remoteLibrary.changes`; pushing an
            // `.update` for `oldID` here would race `drainRemoteRefreshes` and resurrect `oldID`.
            if id.localIdentifier != nil {
                localRotatedIDs.append(id)
            }
        }

        let currentLocal = await timelineStore.assets(for: localRotatedIDs)
        let rotatedStubs: [AssetStub] = localRotatedIDs.compactMap { id in
            guard let stub = currentLocal[id]?.stub, stub.hasLocal else { return nil }
            // Dimensions swap on a quarter turn; publishing the updated stub keeps grid
            // tiles and the viewer's aspect-fit correct without a full rebuild.
            return stub.resized(width: stub.pixelHeight, height: stub.pixelWidth)
        }

        // Invalidate *before* publishing: the update makes the grid reconfigure those cells
        // immediately, and they must not re-request through a cached pre-edit PHAsset.
        invalidateCaches(for: outcome.succeeded + outcome.partiallySucceeded)
        if !rotatedStubs.isEmpty {
            await timelineStore.applyChange(.update(rotatedStubs))
        }
        return outcome
    }

    /// Rotates every facet the asset has (D10).
    ///
    /// The local edit runs first because it is the one the user sees immediately. When it
    /// succeeds, the server copy is replaced with the local rendition, so both hold the same
    /// bytes and stay linked by checksum; only an asset with no local copy has its server
    /// original downloaded and rotated (`rotateRemote`). If the server copy then fails, the local rotation still stands and the failure is reported — reporting
    /// a partial success is more honest than rolling back a correct local edit. The remote leg
    /// is also queued for a background retry (D22), so the failure is not the end of the story —
    /// just because it always throws to report the toast.
    private func rotateOne(asset: Asset, rotator: any AssetRotator, clockwise: Bool) async throws {
        var rotatedSomething = false
        var rotatedLocally = false

        if let localIdentifier = asset.localIdentifier,
           let phAsset = resolver.resolve(localIdentifier) {
            try await editor.applyRotation(asset: phAsset, clockwise: clockwise, rotator: rotator)
            rotatedSomething = true
            rotatedLocally = true
        }

        // Looked up again *after* the local edit: a photo whose upload has just finished is
        // linked in `facet_links` before the timeline marks it as on the server, so the resolved
        // asset can lack an Immich id it already has. Asking only now means an upload that links
        // later has already seen this edit, and `SyncEngine` pushes it (D22).
        var immichID = asset.immichID
        if immichID == nil, let localIdentifier = asset.localIdentifier, let remoteLibrary {
            immichID = try? await remoteLibrary.immichID(forLocalIdentifier: localIdentifier)
        }

        if let immichID, let remoteLibrary {
            do {
                if rotatedLocally, let localIdentifier = asset.localIdentifier {
                    try await remoteLibrary.pushLocalRendition(localIdentifier: localIdentifier)
                } else {
                    try await remoteLibrary.rotateRemote(immichID: immichID,
                                                         clockwise: clockwise,
                                                         rotator: rotator)
                }
                rotatedSomething = true
            } catch {
                let incomplete = error as? ReplacementIncomplete
                // `rotateRemote` queues its own failures, and a push whose upload landed has too.
                if rotatedLocally, incomplete == nil, let localIdentifier = asset.localIdentifier {
                    try? await remoteLibrary.enqueueLocalReconcile(localIdentifier: localIdentifier,
                                                                   immichID: immichID,
                                                                   mediaKind: asset.stub.kind)
                }
                let underlying = incomplete?.underlying ?? error
                if rotatedLocally {
                    throw PartialRotationError.serverCopyNotRotated(underlying: underlying)
                }
                throw underlying
            }
        }

        guard rotatedSomething else { throw RotationError.assetUnavailable }
    }

    // MARK: - Edits from the Edit screen (§13.5)

    /// Shows an edit that has just been saved to the device's photo.
    func refreshAfterEdit(_ id: AssetID) async {
        invalidateCaches(for: [id])
        guard let localIdentifier = id.localIdentifier,
              let phAsset = resolver.resolve(localIdentifier),
              let stub = await timelineStore.assets(for: [id])[id]?.stub, stub.hasLocal else { return }
        await timelineStore.applyChange(.update([
            stub.resized(width: Int32(phAsset.pixelWidth), height: Int32(phAsset.pixelHeight))
        ]))
    }

    /// Replaces the server's copy with the edited one, or queues that for later (D22).
    func pushEdit(of asset: Asset) async throws {
        guard let localIdentifier = asset.localIdentifier, let remoteLibrary else { return }
        // Looked up now rather than taken from `asset`, as in `rotateOne`.
        var immichID = asset.immichID
        if let current = try? await remoteLibrary.immichID(forLocalIdentifier: localIdentifier) {
            immichID = current
        }
        guard let immichID else { return }
        do {
            try await remoteLibrary.pushLocalRendition(localIdentifier: localIdentifier)
        } catch {
            let incomplete = error as? ReplacementIncomplete
            // An upload that landed has been recorded already.
            if incomplete == nil {
                try? await remoteLibrary.enqueueLocalReconcile(localIdentifier: localIdentifier,
                                                               immichID: immichID,
                                                               mediaKind: asset.stub.kind)
            }
            throw incomplete?.underlying ?? error
        }
    }

    // MARK: - Delete (requirement 10)

    func deletePlan(ids: [AssetID]) async -> DeletePlan {
        var plan = DeletePlan()
        let resolved = await timelineStore.fullyResolvedAssets(for: ids)
        for id in ids {
            guard let asset = resolved[id] else { continue }
            switch (asset.stub.hasLocal, asset.stub.hasRemote || asset.immichID != nil) {
            case (true, true): plan.both.append(id)
            case (true, false): plan.localOnly.append(id)
            case (false, true): plan.remoteOnly.append(id)
            case (false, false): break
            }
        }
        return plan
    }

    /// Deletes everywhere the asset exists (D11). Local deletions go through one change request
    /// so iOS shows a single confirmation for the batch; the user can still cancel there, which
    /// is why nothing is removed from the timeline until PhotoKit reports success.
    func delete(ids: [AssetID]) async -> ActionOutcome {
        var outcome = ActionOutcome()
        var localOnly: [AssetID] = []
        var remoteOnly: [AssetID] = []
        var both: [AssetID] = []
        var localIdentifiers: [String] = []
        var immichIDs: [String] = []

        let resolved = await timelineStore.fullyResolvedAssets(for: ids)
        for id in ids {
            guard let asset = resolved[id] else {
                outcome.failures.append((id, RotationError.assetUnavailable))
                continue
            }
            switch (asset.localIdentifier, asset.immichID) {
            case let (localID?, immichID?):
                both.append(id)
                localIdentifiers.append(localID)
                immichIDs.append(immichID)
            case let (localID?, nil):
                localOnly.append(id)
                localIdentifiers.append(localID)
            case let (nil, immichID?):
                remoteOnly.append(id)
                immichIDs.append(immichID)
            case (nil, nil):
                outcome.failures.append((id, RotationError.assetUnavailable))
            }
        }

        let attempted = localOnly + remoteOnly + both
        guard !attempted.isEmpty else { return outcome }

        // Local first: it is the step the user can still cancel, and cancelling must leave the
        // server copy untouched too.
        let phAssets = Array(resolver.resolve(localIdentifiers).values)
        await timelineStore.willDelete(localIdentifiers: localIdentifiers)
        if !phAssets.isEmpty {
            do {
                try await editor.delete(assets: phAssets)
            } catch let error as NSError
                where error.domain == PHPhotosErrorDomain
                && error.code == PHPhotosError.userCancelled.rawValue {
                await timelineStore.didFinishDeleting(localIdentifiers: localIdentifiers, hiddenRemoteIDs: [])
                return outcome
            } catch is CancellationError {
                await timelineStore.didFinishDeleting(localIdentifiers: localIdentifiers, hiddenRemoteIDs: [])
                return outcome
            } catch {
                for id in attempted { outcome.failures.append((id, error)) }
                await timelineStore.didFinishDeleting(localIdentifiers: localIdentifiers, hiddenRemoteIDs: [])
                return outcome
            }
        }

        var noteError: Error?
        // Looked up again: an upload can finish while the system's confirmation is on screen.
        if !localIdentifiers.isEmpty, let remoteLibrary {
            var copies = [String: [String]]()
            do {
                copies = try await remoteLibrary.noteLocalDeletion(of: localIdentifiers)
                // Only what is linked to them now. A copy linked to an identical photo since the
                // caller looked is that one's backup.
                immichIDs = remoteOnly.compactMap { resolved[$0]?.immichID }
                let kept = both.filter { copies[resolved[$0]?.localIdentifier ?? ""] == nil }
                both.removeAll(where: kept.contains)
                localOnly += kept
            } catch {
                noteError = error
            }
            await cancelUploads(localIdentifiers)
            immichIDs = Array(Set(immichIDs).union(copies.values.joined()))
            let uploadedMeanwhile = localOnly.filter { copies[$0.localIdentifier ?? ""] != nil }
            localOnly.removeAll(where: uploadedMeanwhile.contains)
            both += uploadedMeanwhile
        }

        // Then the server copy (D11): Immich moves it to its own trash, so this is recoverable.
        // Offline, it is hidden now and deleted once the server can be reached.
        var remoteFailed = false
        if !immichIDs.isEmpty, let remoteLibrary {
            do {
                // Without knowing what identical photos rely on, nothing may go.
                if let noteError { throw noteError }
                try await remoteLibrary.deleteRemote(ids: immichIDs)
            } catch {
                remoteFailed = true
                // Only remote-backed IDs failed; local-only IDs succeeded above.
                for id in remoteOnly + both { outcome.failures.append((id, error)) }
            }
        }

        await timelineStore.didFinishDeleting(localIdentifiers: localIdentifiers,
                                              hiddenRemoteIDs: remoteFailed ? [] : immichIDs)

        if remoteFailed {
            outcome.succeeded = localOnly
            if !localOnly.isEmpty {
                await timelineStore.applyChange(.remove(localOnly))
            }
            if !both.isEmpty {
                // Local copies of `both` were deleted while their server copies survived; refresh
                // so they downgrade to remote-only instead of vanishing from the timeline.
                await timelineStore.refresh()
            }
            invalidateCaches(for: localOnly + both)
        } else {
            outcome.succeeded = attempted
            // PhotoKit's change notification also removes these, but applying directly keeps the
            // grid in step on the same runloop turn.
            // Under its current id too, if an edit has replaced it since the caller looked.
            await timelineStore.applyChange(.remove(Array(Set(attempted + attempted.compactMap { resolved[$0]?.id }))))
            invalidateCaches(for: attempted)
        }
        return outcome
    }

    // MARK: - Free up space (D18, M8)

    /// Candidates for reclaiming device storage: assets that verifiably exist on the server.
    ///
    /// The gate is deliberately strict — checksum-linked *and* recorded as uploaded. "Looks
    /// similar" is never sufficient justification for deleting someone's only copy. The checksum
    /// covers a Live Photo's still alone, so its video is checked for separately.
    func freeUpSpacePlan() async -> FreeUpSpacePlan {
        var plan = FreeUpSpacePlan()
        for asset in await deletableAssets() {
            plan.localIdentifiers.append(asset.localIdentifier)
            plan.reclaimableBytes += LocalAssetExporter.estimatedByteCount(for: asset)
        }
        return plan
    }

    /// - Parameter candidates: limits the search to these photos; nil considers the whole library.
    private func deletableAssets(among candidates: Set<String>? = nil) async -> [PHAsset] {
        guard let remoteLibrary else { return [] }

        var verified: [String: Date]
        let withServerMotion: Set<String>
        do {
            verified = try await remoteLibrary.locallyDeletable()
            withServerMotion = try await remoteLibrary.localIdentifiersWithServerMotion()
        } catch {
            return []
        }
        if let candidates { verified = verified.filter { candidates.contains($0.key) } }
        guard !verified.isEmpty else { return [] }

        // Not the resolver, whose cached `PHAsset` can predate an edit.
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: Array(verified.keys), options: nil)
        return (0..<assets.count).map(assets.object(at:)).filter { asset in
            let identifier = asset.localIdentifier
            return FreeUpSpacePlan.isFullyBackedUp(MediaKind(asset),
                                                   hasServerMotion: withServerMotion.contains(identifier))
                && FreeUpSpacePlan.isUnchanged(modified: asset.modificationDate,
                                               sinceBackup: verified[identifier] ?? .distantPast)
                && !LocalAssetExporter.hasFilesBackupLeavesBehind(asset)
        }
    }

    /// Deletes only the copies in the photo library, after confirming each one with the server.
    /// With iCloud Photos on, that removes them from iCloud and the user's other devices too;
    /// iOS offers no way to delete from one device alone. The server copies and their `remote_assets` rows are
    /// untouched; affected timeline stubs simply lose `hasLocal`.
    func freeUpSpace(_ plan: FreeUpSpacePlan) async -> ActionOutcome {
        var outcome = ActionOutcome()
        guard !plan.isEmpty else { return outcome }
        // The plan may have sat behind a confirmation while a photo was edited, so only what
        // still qualifies is deleted.
        let candidates = await deletableAssets(among: Set(plan.localIdentifiers))
        guard !candidates.isEmpty, let remoteLibrary else { return outcome }

        let assets: [PHAsset]
        do {
            let livePhotos = candidates.filter { MediaKind($0) == .livePhoto }.map(\.localIdentifier)
            let confirmed = try await remoteLibrary.confirmedOnServer(candidates.map(\.localIdentifier),
                                                                      livePhotos: Set(livePhotos))
            assets = candidates.filter { confirmed.contains($0.localIdentifier) }
        } catch {
            // Unconfirmed is not backed up. Nothing is deleted.
            outcome.failures.append((AssetID(raw: "free-up-space"), error))
            return outcome
        }
        let missing = candidates.count - assets.count
        guard !assets.isEmpty else {
            // The cache is behind; without this Settings would offer the same photos again.
            _ = try? await remoteLibrary.syncStream(reset: false)
            outcome.failures.append((AssetID(raw: "free-up-space"), MissingFromServerError(count: missing)))
            return outcome
        }

        do {
            try await editor.delete(assets: assets)
            let ids = assets.map { AssetID.local($0.localIdentifier) }
            outcome.succeeded = ids
            if missing > 0 {
                outcome.failures.append((AssetID(raw: "free-up-space"), MissingFromServerError(count: missing)))
            }
            // The assets remain in the timeline, now as remote-only.
            await timelineStore.refresh()
            invalidateCaches(for: ids)
        } catch let error as NSError
            where error.domain == PHPhotosErrorDomain
            && error.code == PHPhotosError.userCancelled.rawValue {
            // Declined; nothing removed.
        } catch {
            outcome.failures.append((AssetID(raw: "free-up-space"), error))
        }
        // As above, but only now: a long sync before the delete would leave the check out of date.
        if missing > 0 { _ = try? await remoteLibrary.syncStream(reset: false) }
        return outcome
    }

    // MARK: - Cache invalidation

    private func invalidateCaches(for ids: [AssetID]) {
        let localIdentifiers = ids.compactMap { $0.localIdentifier }
        guard !localIdentifiers.isEmpty else { return }
        resolver.invalidate(localIdentifiers)
        imageLoader.resetCaches()
    }
}
