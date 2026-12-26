import Foundation
import GRDB
import Photos

extension RemoteLibraryService {

    // MARK: - Pending edits (D22)
    //
    // Catches up a local edit whose remote leg failed once the server is reachable again — see
    // `PendingEditRecord`'s doc comment for the two reconciliation shapes. Driven from
    // `StartupSequencer` (launch/foreground) and `SyncEngine`'s background task; both already
    // hold a reference here, so nothing new needed registering with the OS to get a retry
    // window (BGTaskScheduler identifiers are a scarce, crash-prone resource — see AGENTS.md).

    /// Queues a rotation to retry, called after the server leg fails regardless of whether the
    /// local facet's own rotation succeeded. Re-enqueuing an asset that already has a pending
    /// edit just resets its retry clock — the partial unique indexes on `pending_edits` make
    /// that an update, not a duplicate row.
    ///
    /// `uploadedID`/`uploadedChecksum` name a replacement that reached the server but whose
    /// old asset was not retired; the retry finishes it before anything else.
    func enqueuePendingRotation(localIdentifier: String?,
                                immichID: String,
                                mediaKind: MediaKind,
                                clockwise: Bool,
                                uploadedID: String? = nil,
                                uploadedChecksum: String? = nil) async throws {
        // Only a remote-only edit needs to remember the operation — a local-backed one is
        // state-based and re-reads PhotoKit fresh at retry time (see PendingEditRecord).
        guard localIdentifier != nil else {
            return try await queueRotation(immichID: immichID, mediaKind: mediaKind,
                                           quarterTurns: uploadedID == nil ? (clockwise ? 1 : 3) : 0,
                                           uploadedID: uploadedID, uploadedChecksum: uploadedChecksum)
        }
        try await upsertPendingEdit(localIdentifier: localIdentifier, immichID: immichID,
                                    editType: .rotation, mediaKind: mediaKind, payload: nil,
                                    uploadedID: uploadedID, uploadedChecksum: uploadedChecksum)
    }

    /// Queues turns of a server-only photo, to be added to any it is already owed, or the rest of
    /// a replacement that includes them all.
    func queueRotation(immichID: String, mediaKind: MediaKind, quarterTurns: Int,
                       uploadedID: String? = nil, uploadedChecksum: String? = nil) async throws {
        let turns = RotationPayload(quarterTurns: quarterTurns)
        guard turns.quarterTurns != 0 || uploadedID != nil else { return }
        try await upsertPendingEdit(localIdentifier: nil, immichID: immichID, editType: .rotation, mediaKind: mediaKind,
                                    payload: uploadedID == nil ? turns.jsonString : nil,
                                    uploadedID: uploadedID, uploadedChecksum: uploadedChecksum)
    }

    func queuedEdit(immichID: String) async throws -> PendingEditRecord? {
        try await database.writer().read { db in
            try PendingEditRecord.filter(sql: "immich_id = ? AND local_identifier IS NULL",
                                         arguments: [immichID]).fetchOne(db)
        }
    }

    /// Queues a push of the local rendition: for an edit whose push failed, or for an asset whose
    /// upload finished after it was edited — the server holds the pre-edit bytes, and nothing
    /// else would ever correct them. `.rotation` covers every edit here, since the row says only
    /// "make the server match this device".
    func enqueueLocalReconcile(localIdentifier: String, immichID: String, mediaKind: MediaKind,
                               uploadedID: String? = nil, uploadedChecksum: String? = nil) async throws {
        try await upsertPendingEdit(localIdentifier: localIdentifier, immichID: immichID,
                                    editType: .rotation, mediaKind: mediaKind, payload: nil,
                                    uploadedID: uploadedID, uploadedChecksum: uploadedChecksum)
    }

    private func upsertPendingEdit(localIdentifier: String?,
                                   immichID: String,
                                   editType: PendingEditRecord.EditType,
                                   mediaKind: MediaKind,
                                   payload: String?,
                                   uploadedID: String? = nil,
                                   uploadedChecksum: String? = nil) async throws {
        let writer = try database.writer()
        let now = Date().timeIntervalSince1970
        try await writer.write { db in
            // A server-only photo may have been replaced by another edit since the caller looked.
            let isTurn = localIdentifier == nil && uploadedID == nil
            let immichID = isTurn ? try Self.currentID(for: immichID, in: db) : immichID
            // Deleted while the edit was failing.
            guard try !Self.isDeleted(db, immichID) else {
                if let uploadedID, uploadedID != immichID { try Self.noteDeletedEdit(db, uploadedID) }
                return
            }
            if let uploadedID, uploadedID != immichID,
               try Self.noteDeletedEdit(db, ofPhoto: localIdentifier, newID: uploadedID, isNew: nil) { return }
            try PendingEditRecord.upsert(db, localIdentifier: localIdentifier, immichID: immichID,
                                         editType: editType, mediaKind: mediaKind, payload: payload,
                                         uploadedID: uploadedID, uploadedChecksum: uploadedChecksum,
                                         now: now)
        }
    }

    /// Drains the queue, one edit at a time. Safe to call often — each edit either reconciles
    /// and clears, or fails and waits (D22). Having no network or being signed out stops the
    /// drain without counting against anything, and so do a few server errors in a row.
    func retryPendingEdits() async {
        guard !isRetryingEdits else { return }
        isRetryingEdits = true
        defer { isRetryingEdits = false }

        do {
            try await sendDeletions()
        } catch {
            Log.immich.info("Queued deletes still waiting: \(error.localizedDescription, privacy: .public)")
        }
        do {
            try await relinkSupersededMotions()
        } catch {
            Log.immich.error("Couldn't re-link an edited Live Photo: \(error.localizedDescription, privacy: .public)")
        }

        guard let writer = try? database.writer() else { return }
        let now = Date().timeIntervalSince1970
        let edits = (try? await writer.read { db in
            try PendingEditRecord
                .filter(sql: "next_attempt_at <= ?", arguments: [now])
                .order(sql: "next_attempt_at, updated_at")
                .fetchAll(db)
        }) ?? []
        guard !edits.isEmpty else { return }

        var serverErrors = 0
        for edit in edits {
            do {
                try Task.checkCancellation()
                try await reconcile(edit)
                try await clearPendingEdit(edit)
                serverErrors = 0
            } catch {
                var underlying = error
                if let incomplete = error as? ReplacementIncomplete {
                    underlying = incomplete.underlying
                }
                if RetryPolicy.stopsQueue(underlying) { return }
                Log.immich.error("Pending edit retry failed: \(underlying.localizedDescription, privacy: .public)")
                try? await bumpPendingEditFailure(id: edit.id, error: underlying.localizedDescription)
                if RetryPolicy.kind(of: underlying) == .transient {
                    serverErrors += 1
                    if serverErrors == Self.maxServerErrors { return }
                }
            }
        }
    }

    /// This many in a row mean the server is in trouble, not the edits.
    private static let maxServerErrors = 3

    private func reconcile(_ edit: PendingEditRecord) async throws {
        switch edit.editType {
        case .rotation:
            try await reconcileRotation(edit)
        }
    }

    private func reconcileRotation(_ edit: PendingEditRecord) async throws {
        if let localIdentifier = edit.localIdentifier {
            try await pushLocalRendition(localIdentifier: localIdentifier)
        } else {
            guard edit.uploadedID != nil || edit.payload.flatMap(RotationPayload.init(jsonString:)) != nil else {
                throw RotationError.assetUnavailable
            }
            guard let rotator = registry.rotator(for: edit.mediaKind) else {
                throw RotationError.unsupportedMediaKind(edit.mediaKind)
            }
            // No turns of its own: the queued ones are read, applied and cleared under the lock.
            try await rotateRemote(immichID: edit.immichID, quarterTurns: 0, rotator: rotator)
        }
    }

    private func queuedEdit(localIdentifier: String) async throws -> PendingEditRecord? {
        try await database.writer().read { db in
            try PendingEditRecord.filter(sql: "local_identifier = ?", arguments: [localIdentifier]).fetchOne(db)
        }
    }

    /// Finishes a replacement that reached the server before its edit failed.
    func finishUploadedReplacement(of edit: PendingEditRecord) async throws {
        guard let newID = edit.uploadedID, let checksum = edit.uploadedChecksum else { return }
        let client = try makeClient()
        var record = try await remoteRecord(for: edit.immichID, client: client)
        let old = try await client.assetInfo(id: edit.immichID)
        record.livePhotoVideoID = old.livePhotoVideoId
        let capture = ReplacementPlan.captureTime(fileCreatedAt: old.fileCreatedAt,
                                                  localDateTime: old.localDateTime,
                                                  fallback: Date(timeIntervalSince1970: record.captureAt))
        // No local identifier: these bytes may no longer be the local photo's, so
        // backup_state is left for a push to settle.
        try await finishReplacement(oldID: edit.immichID, newID: newID, newChecksumHex: checksum,
                                    settling: edit,
                                    isDuplicate: true, capture: capture, record: record,
                                    localIdentifier: nil, localModifiedAt: nil,
                                    width: nil, height: nil,
                                    livePhotoVideoID: try await client.assetInfo(id: newID).livePhotoVideoId)
    }

    /// State-based reconciliation: replaces the server copy with whatever PhotoKit currently
    /// has, rather than replaying whichever rotation(s) were attempted. However many edits
    /// landed locally, in whatever order, the current rendition already *is* the answer.
    ///
    /// This always overwrites a concurrent remote-side change — a deliberate, last-writer-wins
    /// choice, not an attempt at conflict resolution.
    func pushLocalRendition(localIdentifier: String) async throws {
        activePushes[localIdentifier, default: 0] += 1
        defer {
            let left = (activePushes[localIdentifier] ?? 1) - 1
            activePushes[localIdentifier] = left > 0 ? left : nil
        }
        // Two pushes at once would each replace the same server copy, leaving two behind. The
        // second runs after the first and finds the new copy, and often nothing left to send.
        try await photoLock.withLock(localIdentifier) {
            let queued = try await self.queuedEdit(localIdentifier: localIdentifier)
            do {
                // First, or the push would retire the old asset and leave this one beside its own.
                if let queued { try await self.finishUploadedReplacement(of: queued) }
                try await self.pushLocalRenditionLocked(localIdentifier: localIdentifier)
            } catch let error as ReplacementIncomplete {
                // Recorded before the next push may start, which has to finish it.
                try await self.enqueueLocalReconcile(localIdentifier: localIdentifier, immichID: error.oldID,
                                                     mediaKind: error.mediaKind, uploadedID: error.newID,
                                                     uploadedChecksum: error.newChecksumHex)
                throw error
            }
            try await self.clearPendingEdit(queued)
        }
    }

    private func pushLocalRenditionLocked(localIdentifier: String) async throws {
        try Task.checkCancellation()
        // Fetched fresh: the resolver's cached object can predate the edit.
        resolver.invalidate([localIdentifier])
        guard let phAsset = PHAsset.fetchAssets(withLocalIdentifiers: [localIdentifier], options: nil).firstObject else {
            return   // Local asset is gone; nothing left to push. Not an error — just moot.
        }
        guard let immichID = try immichID(forLocalIdentifier: localIdentifier) else {
            return   // No remote facet either (any more); same as above.
        }
        let client = try makeClient()
        let record = try await remoteRecord(for: immichID, client: client)
        let isLive = MediaKind(phAsset) == .livePhoto

        // Read before the bytes, so an edit landing during the read is newer than what is stored.
        let modifiedAt = phAsset.modificationDate
        let sha = try await exporter.checksum(asset: phAsset)
        guard sha != record.checksumHex else {
            if isLive { try await pushMotionIfChanged(of: phAsset, stillID: immichID, client: client) }
            // Already in step. PhotoKit moves the modification date for changes that leave the
            // bytes alone; replacing anyway would cost a new asset id for nothing.
            let writer = try database.writer()
            try await writer.write { db in
                try db.execute(sql: "UPDATE backup_state SET checksum_hex = ?, modified_at = ? WHERE local_identifier = ?",
                               arguments: [sha, modifiedAt?.timeIntervalSince1970, localIdentifier])
            }
            return
        }

        let export = try await exporter.export(asset: phAsset)
        defer { try? FileManager.default.removeItem(at: export.fileURL) }
        // The photo changed between the two reads; the retry will see the settled state.
        guard export.sha1Hex == sha else { throw RotationError.assetUnavailable }

        var motion = ReplacementMotion.none
        if isLive {
            do {
                let video = try await exporter.exportMotion(asset: phAsset)
                motion = .file(video.fileURL, filename: video.filename)
            } catch LocalAssetExporter.ExportError.noResource {
                motion = .serverCopy
            }
        }
        defer { if case let .file(url, _) = motion { try? FileManager.default.removeItem(at: url) } }

        try await replaceRemoteFile(oldID: immichID, fileURL: export.fileURL,
                                    exportedFilename: export.filename, record: record,
                                    localIdentifier: localIdentifier, localModifiedAt: modifiedAt,
                                    width: phAsset.pixelWidth, height: phAsset.pixelHeight, motion: motion)
    }

    /// Leaves the row if the edit has been queued again since `edit` was read.
    func clearPendingEdit(_ edit: PendingEditRecord?) async throws {
        guard let edit else { return }
        try await database.writer().write { db in
            try db.execute(sql: "DELETE FROM pending_edits WHERE id = ? AND updated_at = ?",
                           arguments: [edit.id, edit.updatedAt])
        }
    }

    /// Takes what a replacement has done out of the queue. Part of recording the replacement, so
    /// that neither a crash nor another edit can come between the two.
    static func settleQueuedEdit(_ db: Database, _ edit: PendingEditRecord, newID: String) throws {
        guard let id = edit.id, var row = try PendingEditRecord.fetchOne(db, key: id) else { return }
        guard edit.uploadedID != nil else {
            // The replacement holds all of it, unless it has been queued again since.
            if row.updatedAt == edit.updatedAt { try row.delete(db) }
            return
        }
        // Turns asked for after the upload are still owed, now to the replacement. That can be
        // an asset with a queue of its own, if the server had these bytes already.
        if row.localIdentifier == nil {
            let turns = row.quarterTurns
            try row.delete(db)
            guard turns != 0 else { return }
            try PendingEditRecord.upsert(db, localIdentifier: nil, immichID: newID, editType: row.editType,
                                         mediaKind: row.mediaKind, payload: RotationPayload(quarterTurns: turns).jsonString,
                                         uploadedID: nil, uploadedChecksum: nil, now: Date().timeIntervalSince1970)
            return
        }
        row.immichID = newID
        row.uploadedID = nil
        row.uploadedChecksum = nil
        try row.update(db)
    }

    private func bumpPendingEditFailure(id: Int64?, error: String) async throws {
        guard let id else { return }
        let writer = try database.writer()
        let now = Date().timeIntervalSince1970
        try await writer.write { db in
            let failures = (try Int.fetchOne(db, sql: "SELECT retry_count FROM pending_edits WHERE id = ?",
                                             arguments: [id]) ?? 0) + 1
            try db.execute(sql: """
                UPDATE pending_edits SET retry_count = ?, last_error = ?, updated_at = ?, next_attempt_at = ?
                WHERE id = ?
                """, arguments: [failures, error, now, now + RetryPolicy.delay(afterFailures: failures), id])
        }
    }
}
