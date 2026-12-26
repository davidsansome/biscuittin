import Foundation
import GRDB

extension RemoteLibraryService {

    /// Deletes server assets, now or as soon as the server can be reached. They disappear here
    /// at once either way. Throws, leaving them in place, only when waiting would not help.
    func deleteRemote(ids: [String]) async throws {
        guard !ids.isEmpty else { return }
        let ids = try await noteDeleted(ids)
        do {
            try await sendDeletions()
        } catch where RetryPolicy.kind(of: error) == .transient {
            Log.immich.info("Delete waiting for the server: \(error.localizedDescription, privacy: .public)")
        } catch {
            try await withdrawDeletions(ids)
            throw error
        }
    }

    /// What the server holds of these photos, by local identifier. Read from the links alone,
    /// which know of an upload as soon as it lands; the timeline hears a moment later.
    func serverCopies(of localIdentifiers: [String]) throws -> [String: [String]] {
        guard !hasNoCache, !localIdentifiers.isEmpty else { return [:] }
        return try database.writer().read { db in try Self.serverCopies(of: localIdentifiers, in: db) }
    }

    /// Forgets photos just deleted from this device, and returns the server's copies of them. For
    /// one still uploading, `claimDeletedUpload` catches the new copy when it lands.
    ///
    /// A copy that an identical photo still relies on is linked to that photo instead, and is not
    /// returned.
    func noteLocalDeletion(of localIdentifiers: [String]) throws -> [String: [String]] {
        guard !hasNoCache, !localIdentifiers.isEmpty else { return [:] }
        let (copies, handedOver) = try database.writer().write { db in
            let sharers = try sharers(of: localIdentifiers, in: db)
            for (immichID, other) in sharers {
                try db.execute(sql: "UPDATE facet_links SET local_identifier = ? WHERE immich_id = ?",
                               arguments: [other, immichID])
            }
            let copies = try Self.serverCopies(of: localIdentifiers, in: db)
            for identifier in localIdentifiers {
                // Without its rows, a photo recovered from Recently Deleted is backed up afresh.
                let state = try String.fetchOne(db, sql: "SELECT state FROM backup_state WHERE local_identifier = ?",
                                                arguments: [identifier])
                try db.execute(sql: "DELETE FROM backup_state WHERE local_identifier = ?", arguments: [identifier])
                try MotionQueue.forget(db, identifier)
                // An edit of it can have uploaded a copy and not finished putting it in place.
                let edited = try String.fetchAll(db, sql: """
                    SELECT uploaded_id FROM pending_edits WHERE local_identifier = ? AND uploaded_id IS NOT NULL
                    """, arguments: [identifier])
                try db.execute(sql: "DELETE FROM pending_edits WHERE local_identifier = ?", arguments: [identifier])
                for copy in edited { try Self.noteDeletedEdit(db, copy) }
                try db.execute(sql: "UPDATE facet_links SET local_identifier = NULL WHERE local_identifier = ?",
                               arguments: [identifier])
                // Even with a copy known: a sync can report the new asset before the upload does.
                if state == BackupStateRecord.State.uploading.rawValue {
                    try db.execute(sql: "INSERT OR REPLACE INTO deleted_uploads (local_identifier, deleted_at) VALUES (?, ?)",
                                   arguments: [identifier, Date().timeIntervalSince1970])
                }
            }
            try db.execute(sql: "DELETE FROM facet_links WHERE local_identifier IS NULL AND immich_id IS NULL")
            return (copies, !sharers.isEmpty)
        }
        if handedOver { changesContinuation.yield(.links) }
        return copies
    }

    /// Whether the photo behind a finished upload was deleted while it was on its way. If so, the
    /// new asset is marked for deletion instead of being linked.
    static func claimDeletedUpload(_ db: Database, localIdentifier: String,
                                   response: Immich.UploadResponse?) throws -> Bool {
        guard try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM deleted_uploads WHERE local_identifier = ?)",
                                arguments: [localIdentifier]) == true else { return false }
        try db.execute(sql: "DELETE FROM deleted_uploads WHERE local_identifier = ?", arguments: [localIdentifier])
        // A duplicate was on the server before this upload, so it is not this photo's to delete.
        if let response, response.status == "created" { try noteDeleted(db, response.id) }
        return true
    }

    static func serverCopies(of localIdentifiers: [String], in db: Database) throws -> [String: [String]] {
        var copies = [String: [String]]()
        for start in stride(from: 0, to: localIdentifiers.count, by: 500) {
            let chunk = Array(localIdentifiers[start..<min(start + 500, localIdentifiers.count)])
            for row in try Row.fetchAll(db, sql: """
                SELECT local_identifier, immich_id FROM facet_links
                WHERE immich_id IS NOT NULL
                  AND local_identifier IN (\(databaseQuestionMarks(count: chunk.count)))
                """, arguments: StatementArguments(chunk)) {
                copies[row["local_identifier"], default: []].append(row["immich_id"])
            }
        }
        return copies
    }

    /// - Returns: `ids`, and what has replaced any of them since the caller looked.
    private func noteDeleted(_ ids: [String]) async throws -> [String] {
        let all = try await database.writer().write { db in
            let all = Set(ids).union(try ids.map { try Self.currentID(for: $0, in: db) })
            for id in all { try Self.noteDeleted(db, id) }
            try db.execute(sql: "DELETE FROM facet_links WHERE local_identifier IS NULL AND immich_id IS NULL")
            return Array(all)
        }
        changesContinuation.yield(.assets(Set(all)))
        return all
    }

    static func isDeleted(_ db: Database, _ id: String) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM deleted_assets WHERE immich_id = ?)",
                          arguments: [id]) ?? false
    }

    /// Hides an asset, and leaves its deletion to `sendDeletions`.
    static func noteDeleted(_ db: Database, _ id: String) throws {
        try db.execute(sql: """
            INSERT INTO deleted_assets (immich_id, deleted_at) VALUES (?, ?)
            ON CONFLICT(immich_id) DO UPDATE SET deleted_at = excluded.deleted_at, confirmed_at = NULL
            """, arguments: [id, Date().timeIntervalSince1970])
        try db.execute(sql: "UPDATE facet_links SET immich_id = NULL WHERE immich_id = ?", arguments: [id])
        // An edit still queued for it would put an edited copy back. One of those may have been
        // uploaded already.
        let uploaded = try String.fetchAll(db, sql: """
            SELECT uploaded_id FROM pending_edits WHERE immich_id = ? AND uploaded_id IS NOT NULL AND uploaded_id != immich_id
            """, arguments: [id])
        try db.execute(sql: "DELETE FROM pending_edits WHERE immich_id = ?", arguments: [id])
        for copy in uploaded { try noteDeletedEdit(db, copy) }
    }

    /// Whether `oldID` was deleted while its edit was on the way. If so, the edited copy goes too.
    /// `isNew` says whether the edit made `newID`, rather than finding it on the server, if known.
    static func noteDeletedEdit(_ db: Database, oldID: String, newID: String, isNew: Bool?) throws -> Bool {
        guard try isDeleted(db, oldID) else { return false }
        if newID != oldID { try noteDeletedEdit(db, newID, isNew: isNew) }
        return true
    }

    /// The same for one of two identical photos, whose server copy stays for the other.
    static func noteDeletedEdit(_ db: Database, ofPhoto localIdentifier: String?, newID: String, isNew: Bool?) throws -> Bool {
        guard let localIdentifier,
              try BackupStateRecord.filter(sql: "local_identifier = ?", arguments: [localIdentifier]).fetchCount(db) == 0
        else { return false }
        try noteDeletedEdit(db, newID, isNew: isNew)
        return true
    }

    private static func noteDeletedEdit(_ db: Database, _ newID: String, isNew: Bool?) throws {
        switch isNew {
        case true?: try noteDeleted(db, newID)
        case false?: break   // an asset of its own
        case nil: try noteDeletedEdit(db, newID)
        }
    }

    /// Deletes the result of an edit whose photo was deleted. One already in the cache may be an
    /// asset of its own, with the same bytes, so it is left for the user to judge.
    static func noteDeletedEdit(_ db: Database, _ id: String) throws {
        guard try !RemoteAssetRecord.exists(db, key: id) else { return }
        try noteDeleted(db, id)
    }

    /// The asset is wanted again: a photo on this device has just been matched to it.
    static func forgetDeletion(_ db: Database, of id: String) throws {
        try db.execute(sql: "DELETE FROM deleted_assets WHERE immich_id = ?", arguments: [id])
    }

    private func withdrawDeletions(_ ids: [String]) async throws {
        try await database.writer().write { db in
            for id in ids {
                try db.execute(sql: "DELETE FROM deleted_assets WHERE immich_id = ? AND confirmed_at IS NULL",
                               arguments: [id])
            }
        }
        changesContinuation.yield(.assets(Set(ids)))
    }

    /// Tells the server about every delete it has not accepted yet.
    func sendDeletions() async throws {
        let ids = try await database.writer().read { db in
            try String.fetchAll(db, sql: "SELECT immich_id FROM deleted_assets WHERE confirmed_at IS NULL ORDER BY deleted_at")
        }
        guard !ids.isEmpty else { return }
        let client = try makeClient()
        let generation = sessionGeneration
        for start in stride(from: 0, to: ids.count, by: 500) {
            let chunk = Array(ids[start..<min(start + 500, ids.count)])
            try await trashOnServer(chunk, client: client)
            // The account may have changed meanwhile, and the cache with it.
            guard generation == sessionGeneration else { return }
            try await database.writer().write { db in
                let marks = databaseQuestionMarks(count: chunk.count)
                try db.execute(sql: "UPDATE remote_assets SET is_trashed = 1 WHERE immich_id IN (\(marks))",
                               arguments: StatementArguments(chunk))
                try db.execute(sql: "UPDATE deleted_assets SET confirmed_at = ? WHERE immich_id IN (\(marks))",
                               arguments: [Date().timeIntervalSince1970] + StatementArguments(chunk))
            }
            changesContinuation.yield(.assets(Set(chunk)))
        }
    }

    /// Moves assets to the server's trash. Immich refuses a whole batch if it does not know one
    /// of the ids, so a refused batch is halved until only those are left. They are already
    /// gone, which is what was asked for.
    func trashOnServer(_ ids: [String], client: ImmichClient) async throws {
        guard !ids.isEmpty else { return }
        do {
            try await client.deleteAssets(ids: ids)
        } catch let error as ImmichError where Self.meansUnknownAsset(error) {
            guard ids.count > 1 else { return }
            let middle = ids.count / 2
            try await trashOnServer(Array(ids[..<middle]), client: client)
            try await trashOnServer(Array(ids[middle...]), client: client)
        }
    }

    private static func meansUnknownAsset(_ error: ImmichError) -> Bool {
        switch error {
        // "Not found or no asset.delete access". Any other refusal is about the request.
        case let .rejected(message): message.localizedCaseInsensitiveContains("asset.delete")
        default: false
        }
    }
}
