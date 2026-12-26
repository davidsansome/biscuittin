import Foundation
import GRDB
import Photos

extension RemoteLibraryService {

    // MARK: - Remote mutations

    /// Rotates the server's copy of an asset that has no local copy (M7, D10), by downloading,
    /// rotating and re-uploading it. An asset with a local copy is rotated locally and that
    /// rendition pushed instead (`pushLocalRendition`), so both copies hold the same bytes.
    ///
    /// Immich v3.1.0 has **no endpoint that replaces an existing asset's file** — verified
    /// against a real server: `PUT/POST /api/assets/{id}/original`, `/file` and `/replace` all
    /// return the route-missing response, and there is no server-side edit or rotate route
    /// either. So "rotate the server copy" has to be expressed as upload-the-rotated-file then
    /// trash the old asset.
    ///
    /// The rotated copy is a *new* asset id. Albums, shared links and favorites are copied to it.
    func rotateRemote(immichID: String, clockwise: Bool, rotator: any AssetRotator) async throws {
        try await rotateRemote(immichID: immichID, quarterTurns: clockwise ? 1 : 3, rotator: rotator)
    }

    /// Applies `quarterTurns` (normalized mod 4) clockwise 90° turns to a remote-only asset.
    ///
    /// Rotations of one photo take turns, each starting from the result of the one before. Two
    /// at once would both start from the same original, and one would be lost.
    func rotateRemote(immichID: String, quarterTurns: Int, rotator: any AssetRotator) async throws {
        var id = try currentID(for: immichID)
        while true {
            let locked = id
            let done = try await photoLock.withLock(locked) {
                // Replaced while waiting: whoever wants the replacement waits under its id.
                guard try await self.currentID(for: locked) == locked else { return false }
                do {
                    return try await self.rotateRemoteLocked(immichID: locked, quarterTurns: quarterTurns, rotator: rotator)
                } catch RotationError.animationWouldBeLost {
                    // It would be refused every time.
                    try await self.clearPendingEdit(self.queuedEdit(immichID: locked))
                    throw RotationError.animationWouldBeLost
                } catch {
                    // Recorded before the next rotation may start. An upload that landed holds
                    // these turns and any queued before them.
                    let landed = error as? ReplacementIncomplete
                    try await self.queueRotation(immichID: landed?.oldID ?? locked, mediaKind: rotator.supportedKind,
                                                 quarterTurns: landed == nil ? quarterTurns : 0,
                                                 uploadedID: landed?.newID, uploadedChecksum: landed?.newChecksumHex)
                    throw error
                }
            }
            if done { return }
            id = try currentID(for: id)
        }
    }

    /// The asset now standing in for `immichID`, which is itself unless an edit replaced it.
    func currentID(for immichID: String) throws -> String {
        try database.writer().read { db in try Self.currentID(for: immichID, in: db) }
    }

    /// The retired ids among `immichIDs`, and what replaced each.
    func replacements(for immichIDs: [String]) throws -> [String: String] {
        guard !hasNoCache, !immichIDs.isEmpty else { return [:] }
        return try database.writer().read { db in
            var found = [String: String]()
            for start in stride(from: 0, to: immichIDs.count, by: 500) {
                let chunk = Array(immichIDs[start..<min(start + 500, immichIDs.count)])
                for row in try Row.fetchAll(db, sql: """
                    SELECT old_id, new_id FROM replaced_assets
                    WHERE old_id IN (\(databaseQuestionMarks(count: chunk.count)))
                    """, arguments: StatementArguments(chunk)) {
                    found[row["old_id"]] = row["new_id"]
                }
            }
            return found
        }
    }

    static func currentID(for immichID: String, in db: Database) throws -> String {
        try String.fetchOne(db, sql: "SELECT new_id FROM replaced_assets WHERE old_id = ?",
                            arguments: [immichID]) ?? immichID
    }

    /// Every entry points at the newest asset, so a lookup never has to follow a chain.
    private static func recordReplacement(_ db: Database, oldID: String, newID: String) throws {
        // The bytes can come back to an asset that was itself replaced earlier.
        try db.execute(sql: "DELETE FROM replaced_assets WHERE old_id = ?", arguments: [newID])
        try db.execute(sql: "UPDATE replaced_assets SET new_id = ? WHERE new_id = ?", arguments: [newID, oldID])
        try db.execute(sql: "INSERT OR REPLACE INTO replaced_assets (old_id, new_id, replaced_at) VALUES (?, ?, ?)",
                       arguments: [oldID, newID, Date().timeIntervalSince1970])
    }

    /// Returns false when the photo's current asset has changed and there may be more to do.
    private func rotateRemoteLocked(immichID: String, quarterTurns: Int, rotator: any AssetRotator) async throws -> Bool {
        try Task.checkCancellation()
        if try await database.writer().read({ db in try Self.isDeleted(db, immichID) }) { return true }
        // Turns queued by an earlier failure go first, or together with this one. Left in the
        // queue they would later be applied to the asset this replaces, bringing it back.
        let queued = try await queuedEdit(immichID: immichID)
        if let queued, queued.uploadedID != nil, queued.uploadedChecksum != nil {
            try await finishUploadedReplacement(of: queued)
            return false   // to go on with the replacement, under its own lock
        }
        let turns = (((quarterTurns + (queued?.quarterTurns ?? 0)) % 4) + 4) % 4
        guard turns != 0 else {
            try await clearPendingEdit(queued)
            return true
        }

        let client = try makeClient()
        let record = try await remoteRecord(for: immichID, client: client)
        let filename = Self.safeFilename(for: record, immichID: immichID)

        let current = try await client.assetInfo(id: immichID)
        // Deleted, perhaps on another device. An edited copy would bring it back.
        guard current.isTrashed != true else {
            try await clearPendingEdit(queued)
            return true
        }

        let downloaded = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-rotate-\(UUID().uuidString)-\(filename)")
        try await client.downloadOriginal(id: immichID, to: downloaded)
        defer { try? FileManager.default.removeItem(at: downloaded) }

        let rotated = try await Self.rotate(downloaded, turns: turns, rotator: rotator)
        defer { try? FileManager.default.removeItem(at: rotated) }

        // A Live Photo's video turns with its still.
        var motion = ReplacementMotion.serverCopy
        if let motionID = current.livePhotoVideoId {
            let video = try await downloadOriginal(immichID: motionID)
            defer { try? FileManager.default.removeItem(at: video.fileURL) }
            motion = .file(try await Self.rotate(video.fileURL, turns: turns, rotator: MotionRotator()),
                           filename: video.filename)
        }
        defer { if case let .file(url, _) = motion { try? FileManager.default.removeItem(at: url) } }

        try await replaceRemoteFile(oldID: immichID, settling: queued, fileURL: rotated, exportedFilename: filename,
                                    record: record, localIdentifier: nil, localModifiedAt: nil,
                                    width: nil, height: nil, swapDimensions: turns != 2, motion: motion)
        return true
    }

    private static func rotate(_ fileURL: URL, turns: Int, rotator: any AssetRotator) async throws -> URL {
        guard turns == 2 else {
            return try await rotator.rotateRemoteOriginal(fileURL: fileURL, clockwise: turns == 1)
        }
        let half = try await rotator.rotateRemoteOriginal(fileURL: fileURL, clockwise: true)
        defer { try? FileManager.default.removeItem(at: half) }
        return try await rotator.rotateRemoteOriginal(fileURL: half, clockwise: true)
    }

    /// Downloads an original to a temporary file the caller owns. Changes nothing on the server.
    func downloadOriginal(immichID: String) async throws -> (fileURL: URL, filename: String) {
        let client = try makeClient()
        let record = try await remoteRecord(for: immichID, client: client)
        let filename = Self.safeFilename(for: record, immichID: immichID)
        let destination = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote-original-\(UUID().uuidString)-\(filename)")
        try await client.downloadOriginal(id: immichID, to: destination)
        return (destination, filename)
    }

    /// The server's file name reduced to something safe to use in a local path.
    private static func safeFilename(for record: RemoteAssetRecord, immichID: String) -> String {
        let lastComponent = ((record.fileName ?? "") as NSString).lastPathComponent
        return (lastComponent.isEmpty || lastComponent == "." || lastComponent == "..")
            ? "\(immichID).jpg" : lastComponent
    }

    /// The cached row for `immichID`, or the server's own description of the asset when there
    /// is none yet.
    ///
    /// A photo this device has just uploaded is linked in `facet_links` straight away, so the
    /// timeline shows it as on the server, but its `remote_assets` row only arrives with the
    /// next sync stream — which runs on launch, foreground and pull-to-refresh, not after an
    /// upload. Requiring the cached row made every rotation in that window fail its server leg.
    func remoteRecord(for immichID: String, client: ImmichClient) async throws -> RemoteAssetRecord {
        if let cached = try record(for: immichID) { return cached }
        return RemoteAssetRecord(try await client.assetInfo(id: immichID))
    }

    /// Uploads `fileURL` as `oldID`'s replacement, retires the original, and repoints local
    /// state to the new id. Shared by `rotateRemote` (rotate the remote's own download) and
    /// `pushLocalRendition` (push a local photo's current rendition).
    ///
    /// The replacement is uploaded with the original's true capture instant, which v3.1.0
    /// honours. Without that the new asset would take "now" as its capture date and jump to
    /// the top of the timeline.
    ///
    /// `localIdentifier` is set when `fileURL` is that local photo's current rendition.
    ///
    /// A replacement is a new asset, so it is a Live Photo only if it is given a video. That is
    /// uploaded first, letting the new still arrive already paired: the old still, and the only
    /// link to its video, are trashed straight after.
    func replaceRemoteFile(oldID: String, settling edit: PendingEditRecord? = nil, fileURL: URL, exportedFilename: String,
                           record: RemoteAssetRecord, localIdentifier: String?,
                           localModifiedAt: Date?, width: Int?, height: Int?,
                           swapDimensions: Bool = true,
                           motion: ReplacementMotion = .serverCopy) async throws {
        let client = try makeClient()
        let old = try await client.assetInfo(id: oldID)
        var record = record
        record.livePhotoVideoID = old.livePhotoVideoId
        let capture = ReplacementPlan.captureTime(fileCreatedAt: old.fileCreatedAt,
                                                  localDateTime: old.localDateTime,
                                                  fallback: Date(timeIntervalSince1970: record.captureAt))
        let name = ReplacementPlan.filename(serverName: old.originalFileName ?? record.fileName,
                                            exportedName: exportedFilename)
        let motionID: String?
        switch motion {
        case .none: motionID = nil
        case .serverCopy: motionID = old.livePhotoVideoId
        case let .file(url, filename):
            motionID = try await uploadMotion(fileURL: url, filename: filename, capturedAt: capture.instant,
                                              client: client)
        }
        let upload = try await client.uploadReplacement(fileURL: fileURL,
                                                        filename: name,
                                                        deviceID: session.deviceID,
                                                        fileCreatedAt: capture.instant,
                                                        fileModifiedAt: capture.instant,
                                                        livePhotoVideoID: motionID)
        do {
            // A duplicate is an asset that existed already, so the upload's own fields were ignored.
            if upload.isDuplicate, let motionID, try await !database.writer().read({ db in try Self.isDeleted(db, oldID) }) {
                try await client.linkLivePhoto(stillID: upload.id, motionID: motionID)
            }
            try await finishReplacement(oldID: oldID, newID: upload.id,
                                        newChecksumHex: upload.checksumHex, settling: edit, isNew: !upload.isDuplicate,
                                        isDuplicate: upload.isDuplicate, capture: capture,
                                        record: record, localIdentifier: localIdentifier,
                                        localModifiedAt: localModifiedAt, width: width, height: height,
                                        swapDimensions: swapDimensions, livePhotoVideoID: motionID)
        } catch {
            // Cancellation included: the upload did happen.
            throw ReplacementIncomplete(oldID: oldID, mediaKind: record.mediaKind, newID: upload.id, newChecksumHex: upload.checksumHex,
                                        underlying: error)
        }
    }

    /// Everything after the upload. Also what a retry calls when a pending edit remembers an
    /// upload whose replacement never finished.
    ///
    /// `edit` is the queued edit this completes, if any.
    func finishReplacement(oldID: String, newID: String, newChecksumHex: String,
                           settling edit: PendingEditRecord? = nil, isNew: Bool? = nil,
                           isDuplicate: Bool, capture: (instant: Date, offsetSeconds: Int),
                           record: RemoteAssetRecord, localIdentifier: String?,
                           localModifiedAt: Date?, width: Int?, height: Int?,
                           swapDimensions: Bool = true, livePhotoVideoID: String?) async throws {
        // Checked again when the result is recorded; here it saves bringing `newID` out of the trash.
        let photo = localIdentifier ?? edit?.localIdentifier
        let wasDeleted = try await database.writer().write { db in
            if try Self.noteDeletedEdit(db, oldID: oldID, newID: newID, isNew: isNew) { return true }
            return newID == oldID ? false : try Self.noteDeletedEdit(db, ofPhoto: photo, newID: newID, isNew: isNew)
        }
        if wasDeleted {
            try? await sendDeletions()
            return
        }
        var sharer: String?
        // `newID == oldID`: the server already holds these bytes as this very asset.
        if newID != oldID {
            let client = try makeClient()
            if isDuplicate {
                // The server may hold these bytes in its trash, which is no home for the photo.
                try await ensureLive(immichID: newID, client: client)
            }
            do {
                try await client.copyAssetDetails(from: oldID, to: newID)
            } catch where RetryPolicy.kind(of: error) != .transient {
                // An API key may lack this one permission. The edit itself matters more.
                Log.immich.error("Couldn't copy albums to an edited photo: \(error.localizedDescription, privacy: .public)")
            }
            // The multipart timestamps only stick when the file carries no date of its own,
            // which is true of a rotated JPEG but not a remuxed video, and a duplicate keeps
            // whatever date it already had.
            try await client.updateCaptureDate(id: newID, to: capture.instant,
                                               offsetSeconds: capture.offsetSeconds)
            // Only trash the original once the replacement is safely stored, and only if no
            // identical photo here has it as its backup.
            sharer = try self.sharer(of: oldID, besides: photo)
            // Deleted since: its copy may have been handed over to a photo that has gone as well.
            if try await database.writer().write({ db in
                try Self.noteDeletedEdit(db, ofPhoto: photo, newID: newID, isNew: isNew)
            }) {
                try? await sendDeletions()
                return
            }
            if sharer == nil { try await trashOnServer([oldID], client: client) }
        }
        try await repointAfterReplacement(oldID: oldID, newID: newID, newChecksumHex: newChecksumHex, settling: edit, isNew: isNew,
                                          record: record, localIdentifier: localIdentifier,
                                          localModifiedAt: localModifiedAt, width: width, height: height,
                                          swapDimensions: swapDimensions, livePhotoVideoID: livePhotoVideoID, sharer: sharer)
    }

    // MARK: - Live Photo videos (§23)

    /// Uploads a Live Photo's video out of sight of the timeline, and returns its id.
    private func uploadMotion(fileURL: URL, filename: String, capturedAt: Date,
                              client: ImmichClient) async throws -> String {
        let upload = try await client.uploadReplacement(fileURL: fileURL, filename: filename,
                                                        deviceID: session.deviceID,
                                                        fileCreatedAt: capturedAt, fileModifiedAt: capturedAt,
                                                        isHidden: true)
        if upload.isDuplicate { try await ensureLive(immichID: upload.id, client: client) }
        return upload.id
    }

    /// Pairs a video already on the server with its still, there and in the cache.
    func linkMotion(_ motionID: String, stillID: String, client: ImmichClient) async throws {
        try await client.linkLivePhoto(stillID: stillID, motionID: motionID)
        try await database.writer().write { db in
            try db.execute(sql: "UPDATE remote_assets SET live_photo_video_id = ? WHERE immich_id = ?",
                           arguments: [motionID, stillID])
        }
        changesContinuation.yield(.assets([stillID]))
    }

    /// Brings the server's video in line with this device's after a change that left the still
    /// alone, such as trimming it in Photos.
    func pushMotionIfChanged(of phAsset: PHAsset, stillID: String, client: ImmichClient) async throws {
        let identifier = phAsset.localIdentifier
        let still = try await client.assetInfo(id: stillID)
        guard let current = still.livePhotoVideoId else {
            // Nothing to replace. The backup queue sends it, on the user's terms for uploads.
            try await database.writer().write { db in
                if try MotionQueue.entry(db, identifier)?.state == .done { try MotionQueue.requeue(db, identifier) }
            }
            return
        }
        let export: LocalAssetExporter.Export
        do {
            export = try await exporter.exportMotion(asset: phAsset)
        } catch LocalAssetExporter.ExportError.noResource {
            return
        }
        defer { try? FileManager.default.removeItem(at: export.fileURL) }
        guard try await client.assetInfo(id: current).checksumHex != export.sha1Hex else { return }

        let motionID = try await uploadMotion(fileURL: export.fileURL, filename: export.filename,
                                              capturedAt: export.createdAt, client: client)
        try await linkMotion(motionID, stillID: stillID, client: client)
        try await database.writer().write { db in
            try Self.recordMotionReplacement(db, stillID: stillID, motionID: motionID, superseded: current)
            try MotionQueue.markDone(db, identifier, motionID: motionID, now: Date())
        }
    }

    /// Puts back pairings the server has undone.
    ///
    /// While reading an upload's metadata, the server pairs it with any asset carrying the same
    /// Apple content identifier. PhotoKit gives an edit made on this device a new one, but
    /// rotating a server-only photo copies the original's, so until the old pair is purged from
    /// the trash the server can pick the outdated video for the new still.
    func relinkSupersededMotions() async throws {
        let undone = try await database.writer().read { db in
            try Row.fetchAll(db, sql: """
                SELECT m.still_id, m.motion_id FROM motion_replacements m
                JOIN remote_assets r ON r.immich_id = m.still_id
                WHERE r.live_photo_video_id != m.motion_id
                  AND r.live_photo_video_id IN (SELECT superseded_id FROM motion_replacements)
                """).map { (still: $0["still_id"] as String, motion: $0["motion_id"] as String) }
        }
        guard !undone.isEmpty else { return }
        let client = try makeClient()
        for pair in undone {
            try await linkMotion(pair.motion, stillID: pair.still, client: client)
        }
    }

    private static func recordMotionReplacement(_ db: Database, stillID: String, motionID: String,
                                                superseded: String) throws {
        try db.execute(sql: """
            INSERT INTO motion_replacements (still_id, motion_id, superseded_id) VALUES (?, ?, ?)
            ON CONFLICT(still_id) DO UPDATE SET
                motion_id = excluded.motion_id, superseded_id = excluded.superseded_id
            """, arguments: [stillID, motionID, superseded])
    }

    /// The video behind a server Live Photo, the user's own or a partner's.
    func livePhotoVideoID(for immichID: String) async throws -> String? {
        let cached = try await database.writer().read { db in
            try String.fetchOne(db, sql: """
                SELECT live_photo_video_id FROM remote_assets WHERE immich_id = ? AND live_photo_video_id IS NOT NULL
                UNION ALL
                SELECT live_photo_video_id FROM partner_assets WHERE immich_id = ? AND live_photo_video_id IS NOT NULL
                """, arguments: [immichID, immichID])
        }
        if let cached { return cached }
        return try await makeClient().assetInfo(id: immichID).livePhotoVideoId
    }

    /// Swaps the replacement in for the old asset locally, so the grid updates without waiting
    /// for the next metadata sync.
    ///
    /// The link is re-keyed to the new bytes' checksum: a full sync replay drops any link whose
    /// checksum does not match its server row. `width`/`height` are the authoritative new
    /// dimensions when known; omitting them swaps the old ones for a 90° replacement (when
    /// `newID != oldID` and `swapDimensions` is true).
    private func repointAfterReplacement(oldID: String, newID: String, newChecksumHex: String,
                                         settling edit: PendingEditRecord?, isNew: Bool?,
                                         record: RemoteAssetRecord, localIdentifier: String?,
                                         localModifiedAt: Date?, width: Int?, height: Int?,
                                         swapDimensions: Bool, livePhotoVideoID: String?, sharer: String?) async throws {
        let writer = try database.writer()
        let wasDeleted = try await writer.write { db -> Bool in
            if try Self.noteDeletedEdit(db, oldID: oldID, newID: newID, isNew: isNew) { return true }
            let photo = localIdentifier ?? edit?.localIdentifier
            if sharer != nil, try Self.noteDeletedEdit(db, ofPhoto: photo, newID: newID, isNew: isNew) { return true }
            var linkedLocal = try photo ?? String.fetchOne(db, sql: """
                SELECT local_identifier FROM facet_links
                WHERE immich_id = ? AND local_identifier IS NOT NULL LIMIT 1
                """, arguments: [oldID])

            // The link is the other photo's, which keeps the original.
            if photo == nil, linkedLocal == sharer { linkedLocal = nil }

            var replaced = record
            replaced.immichID = newID
            replaced.checksumHex = newChecksumHex
            // The next sync replaces this row with the server's own; this bridges until then.
            if let width, let height {
                replaced.width = width
                replaced.height = height
            } else if newID != oldID, swapDimensions {
                replaced.width = width ?? record.height
                replaced.height = height ?? record.width
            } else {
                replaced.width = width ?? record.width
                replaced.height = height ?? record.height
            }
            replaced.livePhotoVideoID = livePhotoVideoID
            if let livePhotoVideoID, let superseded = record.livePhotoVideoID, superseded != livePhotoVideoID {
                try Self.recordMotionReplacement(db, stillID: newID, motionID: livePhotoVideoID,
                                                 superseded: superseded)
            }
            replaced.isTrashed = false
            replaced.updatedAt = Date().timeIntervalSince1970
            try replaced.save(db)
            if newID != oldID, sharer == nil {
                try db.execute(sql: "DELETE FROM remote_assets WHERE immich_id = ?", arguments: [oldID])
                try Self.recordReplacement(db, oldID: oldID, newID: newID)
            }

            if let edit { try Self.settleQueuedEdit(db, edit, newID: newID) }

            try db.execute(sql: "UPDATE facet_links SET immich_id = NULL WHERE immich_id IN (?, ?)",
                           arguments: [oldID, newID])
            if let linkedLocal {
                try db.execute(sql: "DELETE FROM facet_links WHERE local_identifier = ?",
                               arguments: [linkedLocal])
            }
            try db.execute(sql: """
                INSERT INTO facet_links (checksum_hex, local_identifier, immich_id) VALUES (?, ?, ?)
                ON CONFLICT(checksum_hex) DO UPDATE SET
                    local_identifier = excluded.local_identifier, immich_id = excluded.immich_id
                """, arguments: [newChecksumHex, linkedLocal, newID])
            if let sharer {
                try db.execute(sql: """
                    INSERT INTO facet_links (checksum_hex, local_identifier, immich_id) VALUES (?, ?, ?)
                    ON CONFLICT(checksum_hex) DO UPDATE SET
                        local_identifier = excluded.local_identifier, immich_id = excluded.immich_id
                    """, arguments: [record.checksumHex, sharer, oldID])
            }
            try db.execute(sql: "DELETE FROM facet_links WHERE local_identifier IS NULL AND immich_id IS NULL")

            // Only when the bytes pushed are the local photo's own: otherwise backup_state
            // would claim a checksum the local photo does not have.
            if let localIdentifier {
                try db.execute(sql: """
                    UPDATE backup_state
                    SET checksum_hex = ?, state = 'uploaded', modified_at = ?, updated_at = ?,
                        retry_count = 0, next_attempt_at = 0, last_error = NULL
                    WHERE local_identifier = ?
                    """, arguments: [newChecksumHex, localModifiedAt?.timeIntervalSince1970,
                                     Date().timeIntervalSince1970, localIdentifier])
                if let livePhotoVideoID {
                    try MotionQueue.markDone(db, localIdentifier, motionID: livePhotoVideoID, now: Date())
                }
            }
            return false
        }
        if wasDeleted {
            // Queued already, so a failure here only delays it.
            try? await sendDeletions()
            return
        }
        // Every rotation and pending-edit retry ends here.
        changesContinuation.yield(.assets([oldID, newID]))
    }

    /// Takes the asset out of the server's trash if it is in it.
    func ensureLive(immichID: String, client: ImmichClient) async throws {
        guard try await client.assetInfo(id: immichID).isTrashed == true else { return }
        try await restoreFromTrash(ids: [immichID], client: client)
    }

    func restoreFromTrash(ids: [String], client: ImmichClient) async throws {
        guard !ids.isEmpty else { return }
        try await client.restoreAssets(ids: ids)
        let writer = try database.writer()
        try await writer.write { db in
            for start in stride(from: 0, to: ids.count, by: 500) {
                let chunk = Array(ids[start..<min(start + 500, ids.count)])
                let placeholders = databaseQuestionMarks(count: chunk.count)
                try db.execute(sql: "UPDATE remote_assets SET is_trashed = 0 WHERE immich_id IN (\(placeholders))",
                               arguments: StatementArguments(chunk))
                try db.execute(sql: "DELETE FROM deleted_assets WHERE immich_id IN (\(placeholders))",
                               arguments: StatementArguments(chunk))
            }
        }
        changesContinuation.yield(.assets(Set(ids)))
    }
}
