import Foundation
import GRDB

/// The queue of Live Photo videos the server still lacks (DESIGN.md §23), kept beside
/// `BackupQueue`'s stills rather than mixed into `backup_state`.
///
/// A Live Photo is backed up in two steps: its still goes through the ordinary pipeline, then
/// its video is uploaded hidden and linked to that still. The still comes first so the photo
/// itself is never held up by its video, and so photos backed up before Live Photos were
/// supported take exactly the same path as new ones.
enum MotionQueue {
    enum State: String {
        /// The server may not have the video yet.
        case owed
        case uploading
        /// The server's still points at a video.
        case done
        /// The video can't be read from this device.
        case unavailable
    }

    struct Entry: Equatable {
        let state: State
        /// A video that reached the server; until `done`, one not linked to its still yet.
        let motionID: String?
        let retryCount: Int
    }

    /// A video can only be linked once its still is on the server and we know which asset it is.
    private static let hasServerStill = """
        EXISTS (SELECT 1 FROM backup_state b
                WHERE b.local_identifier = live_photo_motion.local_identifier AND b.state = 'uploaded')
        AND EXISTS (SELECT 1 FROM facet_links l
                    WHERE l.local_identifier = live_photo_motion.local_identifier AND l.immich_id IS NOT NULL)
        """

    static func entry(_ db: Database, _ identifier: String) throws -> Entry? {
        try Row.fetchOne(db, sql: "SELECT state, motion_id, retry_count FROM live_photo_motion WHERE local_identifier = ?",
                         arguments: [identifier]).map {
            Entry(state: State(rawValue: $0["state"]) ?? .owed, motionID: $0["motion_id"],
                  retryCount: $0["retry_count"])
        }
    }

    /// Records Live Photos not seen before. Ones the server already pairs are settled later,
    /// by `settleFromCache` or by asking the server.
    static func noteLivePhotos(_ db: Database, _ identifiers: [String], now: Date) throws {
        guard !identifiers.isEmpty else { return }
        let known = try Set(String.fetchAll(db, sql: "SELECT local_identifier FROM live_photo_motion"))
        for identifier in identifiers where !known.contains(identifier) {
            try db.execute(sql: "INSERT INTO live_photo_motion (local_identifier, state, updated_at) VALUES (?, 'owed', ?)",
                           arguments: [identifier, now.timeIntervalSince1970])
        }
        try settleFromCache(db)
    }

    /// Settles every video the cached server metadata already shows as linked, without a request.
    static func settleFromCache(_ db: Database) throws {
        try db.execute(sql: """
            UPDATE live_photo_motion SET state = 'done', retry_count = 0, next_attempt_at = 0, last_error = NULL
            WHERE state = 'owed' AND EXISTS (
                SELECT 1 FROM facet_links l JOIN remote_assets r ON r.immich_id = l.immich_id
                WHERE l.local_identifier = live_photo_motion.local_identifier
                  AND r.live_photo_video_id IS NOT NULL)
            """)
    }

    static func candidates(_ db: Database, now: Date, limit: Int) throws -> [String] {
        try String.fetchAll(db, sql: """
            SELECT local_identifier FROM live_photo_motion
            WHERE state = 'owed' AND next_attempt_at <= ? AND \(hasServerStill)
            ORDER BY updated_at ASC LIMIT ?
            """, arguments: [now.timeIntervalSince1970, limit])
    }

    /// What a run can act on now, matching `BackupQueue.actionableCount`.
    static func actionableCount(_ db: Database, now: Date) throws -> Int {
        try Int.fetchOne(db, sql: """
            SELECT COUNT(*) FROM live_photo_motion
            WHERE (state = 'uploading' OR (state = 'owed' AND next_attempt_at <= ?)) AND \(hasServerStill)
            """, arguments: [now.timeIntervalSince1970]) ?? 0
    }

    /// Photos whose still is backed up but whose video is not. Photos still owing their still
    /// are counted by `BackupQueue` already.
    static func counts(_ db: Database) throws -> (remaining: Int, failed: Int, retrying: Int) {
        let row = try Row.fetchOne(db, sql: """
            SELECT COUNT(*) AS remaining,
                   COALESCE(SUM(retry_count >= ?), 0) AS failed,
                   COALESCE(SUM(retry_count > 0 AND retry_count < ?), 0) AS retrying
            FROM live_photo_motion WHERE state IN ('owed', 'uploading') AND \(hasServerStill)
            """, arguments: [BackupQueue.persistentFailureThreshold, BackupQueue.persistentFailureThreshold])
        return (row?["remaining"] ?? 0, row?["failed"] ?? 0, row?["retrying"] ?? 0)
    }

    /// Claims an owed video. False when something else has settled it in the meantime.
    static func markUploading(_ db: Database, _ identifier: String, now: Date) throws -> Bool {
        try db.execute(sql: "UPDATE live_photo_motion SET state = 'uploading', updated_at = ? WHERE local_identifier = ? AND state = 'owed'",
                       arguments: [now.timeIntervalSince1970, identifier])
        return db.changesCount > 0
    }

    /// Back in the queue. `motionID` names a video already on the server that only needs linking.
    static func markOwed(_ db: Database, _ identifier: String, motionID: String?, now: Date) throws {
        try db.execute(sql: """
            UPDATE live_photo_motion SET state = 'owed', motion_id = ?, updated_at = ? WHERE local_identifier = ?
            """, arguments: [motionID, now.timeIntervalSince1970, identifier])
    }

    static func markDone(_ db: Database, _ identifier: String, motionID: String?, now: Date) throws {
        try db.execute(sql: """
            INSERT INTO live_photo_motion (local_identifier, state, motion_id, updated_at) VALUES (?, 'done', ?, ?)
            ON CONFLICT(local_identifier) DO UPDATE SET
                state = 'done', motion_id = excluded.motion_id, updated_at = excluded.updated_at,
                retry_count = 0, next_attempt_at = 0, last_error = NULL
            """, arguments: [identifier, motionID, now.timeIntervalSince1970])
    }

    static func markUnavailable(_ db: Database, _ identifier: String, error: String, now: Date) throws {
        try db.execute(sql: "UPDATE live_photo_motion SET state = 'unavailable', last_error = ?, updated_at = ? WHERE local_identifier = ?",
                       arguments: [error, now.timeIntervalSince1970, identifier])
    }

    static func recordFailure(_ db: Database, _ identifier: String, error: String, now: Date,
                              unavailableAfter: Int? = nil) throws {
        let failures = (try entry(db, identifier)?.retryCount ?? 0) + 1
        if let unavailableAfter, failures >= unavailableAfter {
            return try markUnavailable(db, identifier, error: error, now: now)
        }
        let at = now.timeIntervalSince1970
        try db.execute(sql: """
            UPDATE live_photo_motion
            SET state = 'owed', retry_count = ?, last_error = ?, updated_at = ?, next_attempt_at = ?
            WHERE local_identifier = ?
            """, arguments: [failures, error, at, at + RetryPolicy.delay(afterFailures: failures), identifier])
    }

    /// Returns videos left `uploading` with no transfer behind them to the queue.
    static func releaseOrphans(_ db: Database, live: Set<String>) throws {
        for identifier in try String.fetchAll(db, sql: "SELECT local_identifier FROM live_photo_motion WHERE state = 'uploading'")
        where !live.contains(identifier) {
            try db.execute(sql: "UPDATE live_photo_motion SET state = 'owed' WHERE local_identifier = ?",
                           arguments: [identifier])
        }
    }

    static func resetFailures(_ db: Database) throws {
        try db.execute(sql: """
            UPDATE live_photo_motion
            SET state = CASE state WHEN 'unavailable' THEN 'owed' ELSE state END,
                retry_count = 0, next_attempt_at = 0, last_error = NULL
            WHERE state = 'unavailable' OR retry_count > 0
            """)
    }

    /// The still is uploaded afresh, or to another server: its video has to follow it again.
    static func requeue(_ db: Database, _ identifier: String? = nil) throws {
        try db.execute(sql: """
            UPDATE live_photo_motion
            SET state = 'owed', motion_id = NULL, retry_count = 0, next_attempt_at = 0, last_error = NULL
            WHERE ? IS NULL OR local_identifier = ?
            """, arguments: [identifier, identifier])
    }

    static func forget(_ db: Database, _ identifier: String) throws {
        try db.execute(sql: "DELETE FROM live_photo_motion WHERE local_identifier = ?", arguments: [identifier])
    }
}
