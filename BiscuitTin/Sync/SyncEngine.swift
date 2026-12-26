import Foundation
import Photos
import GRDB
import BackgroundTasks
import UIKit
import os

/// What gets backed up (DESIGN.md D17).
enum SyncScope: Equatable {
    case all
    /// Only assets captured at or after the moment sync was switched on.
    case newOnly(anchor: Date)

    var isNewOnly: Bool {
        if case .newOnly = self { return true }
        return false
    }

    var anchor: Date? {
        if case let .newOnly(anchor) = self { return anchor }
        return nil
    }
}

/// Uploads device photos and videos to Immich (requirement 14, DESIGN.md §12).
///
/// The pipeline is: enumerate → checksum → dedupe against the server → upload. The dedupe step
/// is what makes first run against an already-populated server cheap — most assets come back as
/// duplicates and are marked backed up without transferring a byte.
///
/// Uploads run on a background `URLSession` so they survive app suspension (D12).
///
/// A Live Photo's video follows its still as an upload of its own (`MotionQueue`, §23).
actor SyncEngine {

    static let backgroundTaskIdentifier = "dev.biscuittin.sync"
    static let refreshTaskIdentifier = "dev.biscuittin.refresh"
    /// Continued-processing identifiers must start with the bundle id.
    static let backUpNowTaskIdentifier = "com.davidsansome.biscuittin.backup-now"
    /// Everything the app delegate registers at launch.
    static let backgroundTaskIdentifiers = [backgroundTaskIdentifier, refreshTaskIdentifier,
                                            backUpNowTaskIdentifier]
    private static let checksumBatchSize = 200
    /// Bounds on what is handed to the upload daemon at once. Queueing several at a time
    /// matters in the background: iOS waits longer before each relaunch it makes to report a
    /// completion, so one at a time slows to a crawl. The byte bound caps disk use, since every
    /// queued body is a full copy of its original; one upload is always allowed, however large.
    private static let maxQueuedUploads = 8
    private static let motionBatchSize = 50
    private static let maxQueuedBytes: Int64 = 1 << 30

    private let database: AppDatabase
    private let session: ImmichAuthSession
    private let localLibrary: LocalLibraryService
    private let resolver: PHAssetResolver
    private let exporter: LocalAssetExporter
    private let remoteLibrary: RemoteLibraryService
    private let settings: AppSettings
    private let status: BackupStatusStore
    private let network = NetworkMonitor()
    private let uploader: BackgroundUploader
    private let onServerReachable: (@Sendable () -> Void)?
    private let onServerUnreachable: (@Sendable (URL?, ContinuousClock.Instant) -> Void)?

    private var isRunning = false
    /// The sign-in the current run began under, and so whose server its client is for.
    private var runSignInID: String?
    /// The run in progress. Only one runs at a time.
    private var currentRun: Task<Void, Never>?
    /// A kick arrived during a run, which goes round again rather than dropping it.
    private var rerunRequested = false
    /// A refill waiting to start; see `scheduleRefill`.
    private var pendingRefill: Task<Void, Never>?
    /// Set by kicks from outside, which may follow a library change. An upload finishing
    /// leaves it alone: enumerating the whole library for that would be wasted work.
    private var needsEnumeration = true
    /// Uploads the daemon holds, as of the last count.
    private var uploadsInFlight = 0
    private var rateTicker: Task<Void, Never>?
    private var linksNotice: Task<Void, Never>?
    /// Several uploads can be refused at once; they share one check of the credential.
    private var credentialCheck: (signInID: String?, task: Task<Void, Never>)?
    /// Set when an edit was queued for the server: by an upload that landed bytes older than
    /// the asset it came from (`queueReconcileIfEdited`), or by the library scan.
    private var hasQueuedEdits = false
    /// Set when the server answered but could not take an upload. Uploads wait rather than
    /// sending the whole queue at a server that is restarting.
    private var serverPausedUntil: Date?
    private var serverPause = ServerPause()
    private var serverRetry: Task<Void, Never>?
    private var isServerPaused: Bool { serverPausedUntil.map { $0 > Date() } ?? false }
    /// Tracks when and against which server each in-flight upload was enqueued in this process,
    /// so late failures from before a recovery do not re-raise the offline banner.
    private var enqueuedUploads: [String: (serverURL: URL?, startedAt: ContinuousClock.Instant)] = [:]

    init(database: AppDatabase,
         session: ImmichAuthSession,
         localLibrary: LocalLibraryService,
         resolver: PHAssetResolver,
         exporter: LocalAssetExporter,
         remoteLibrary: RemoteLibraryService,
         settings: AppSettings,
         status: BackupStatusStore,
         uploader: BackgroundUploader = .shared,
         onServerReachable: (@Sendable () -> Void)? = nil,
         onServerUnreachable: (@Sendable (URL?, ContinuousClock.Instant) -> Void)? = nil) {
        self.uploader = uploader
        self.database = database
        self.session = session
        self.localLibrary = localLibrary
        self.resolver = resolver
        self.exporter = exporter
        self.remoteLibrary = remoteLibrary
        self.settings = settings
        self.status = status
        self.onServerReachable = onServerReachable
        self.onServerUnreachable = onServerUnreachable
    }

    // MARK: - Configuration

    nonisolated var isEnabled: Bool { settings.syncEnabled }
    nonisolated var scope: SyncScope { settings.syncScope }
    nonisolated var allowsCellular: Bool { settings.syncAllowsCellular }

    /// Resumes the queue when connectivity returns or Wi-Fi appears, since nothing else would
    /// until the next foreground or background task.
    nonisolated func startMonitoringNetwork() {
        network.start { [weak self] in
            Task { await self?.kick() }
        }
    }

    func setAllowsCellular(_ allowed: Bool) async {
        settings.syncAllowsCellular = allowed
        // Queued transfers keep the permission they were queued with; requeue them without it.
        if !allowed { await uploader.cancelAll() }
        await kick()
    }

    /// Turns backup off and forgets what it covered, on leaving an account. The next one may be
    /// someone else's, and must not start receiving this library without being asked for it.
    ///
    /// The first half takes effect at once, whatever happens to the screen that asked.
    nonisolated func disableForSignOut() {
        settings.syncEnabled = false
        settings.forgetSyncScope()
    }

    /// The second half. A run in progress is told to stop but not waited for, as it may be
    /// fetching a large original from iCloud; it checks before it queues or records anything.
    func stopForSignOut() async {
        disableForSignOut()   // again: enabling it may have been on its way here
        rerunRequested = false
        pendingRefill?.cancel()
        currentRun?.cancel()
        clearServerPause()
        await cancelUploads()
        await status.setError(nil)
        await status.setPhase(.idle)
        await publishStatus(uploading: false)
    }

    /// Stops the transfers the daemon holds. They return to the queue for the next run.
    func cancelUploads() async {
        enqueuedUploads.removeAll()
        await uploader.cancelAll()
    }

    /// For photos that have been deleted. Best effort: the server may have one already, which
    /// `record` then deals with.
    func cancelUploads(of localIdentifiers: [String]) async {
        await uploader.cancel(localIdentifiers: Set(localIdentifiers))
    }

    /// Why uploads cannot use the network right now, or nil when they can.
    private var networkWait: BackupStatusStore.Phase? {
        if !network.isSatisfied { return .waitingForNetwork }
        if network.isExpensive && !allowsCellular { return .waitingForWiFi }
        return nil
    }

    /// Turning sync on requires a scope choice; the settings screen asks for one (D17).
    func setEnabled(_ enabled: Bool, scope newScope: SyncScope?) async {
        guard !enabled || session.isConfigured else { return }
        settings.syncEnabled = enabled
        if let newScope { settings.syncScope = newScope }

        if enabled {
            await resetFailures()
            await kick()
        } else {
            await uploader.cancelAll()
            await publishStatus(uploading: false)
        }
    }

    /// One-way upgrade from "new items only" to "all" (D17). Everything previously excluded
    /// becomes pending; there is no downgrade, which keeps the state model trivial.
    func upgradeScopeToAll() async {
        guard scope.isNewOnly else { return }
        settings.syncScope = .all

        if let writer = try? database.writer() {
            try? await writer.write { db in
                try db.execute(sql: """
                    UPDATE backup_state SET state = ?, updated_at = ?
                    WHERE state = ?
                    """,
                    arguments: [BackupStateRecord.State.pending.rawValue,
                                Date().timeIntervalSince1970,
                                BackupStateRecord.State.outOfScope.rawValue])
            }
        }
        await kick()
    }

    /// Number of assets that would be added by upgrading, for the confirmation copy.
    func outOfScopeCount() async -> Int {
        guard let writer = try? database.writer() else { return 0 }
        return (try? await writer.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM backup_state WHERE state = ?",
                             arguments: [BackupStateRecord.State.outOfScope.rawValue]) ?? 0
        }) ?? 0
    }

    // MARK: - Pipeline

    /// Evaluates the queue and makes as much progress as it can. Safe to call often: a kick
    /// during a run makes that run go round again instead of starting a second one.
    func kick() async {
        needsEnumeration = true
        // Called for a reason to try again now: foreground, a network change, Settings.
        clearServerPause()
        await requestRun()
    }

    /// Puts every failed and ineligible row back in the queue, for an explicit request.
    func resetFailures() async {
        guard let writer = try? database.writer() else { return }
        try? await writer.write { db in try BackupQueue.resetFailures(db) }
    }

    private func clearServerPause() {
        serverPausedUntil = nil
        serverRetry?.cancel()
        serverRetry = nil
    }

    private func pauseForServer() {
        serverPausedUntil = Date().addingTimeInterval(serverPause.take())
        guard serverRetry == nil else { return }
        serverRetry = Task {
            // Loops because a further failure while waiting pushes the pause out.
            while let until = serverPausedUntil, until > Date(), !Task.isCancelled {
                try? await Task.sleep(for: .seconds(until.timeIntervalSinceNow))
            }
            serverRetry = nil
            guard !Task.isCancelled else { return }
            await requestRun()
        }
    }

    private func requestRun() async {
        if currentRun != nil {
            rerunRequested = true
            return
        }
        let run = Task {
            repeat {
                rerunRequested = false
                await runOnce()
            } while rerunRequested && !Task.isCancelled
        }
        currentRun = run
        await withTaskCancellationHandler {
            await run.value
        } onCancel: {
            run.cancel()
        }
        currentRun = nil
        // Requested between the loop's last check and here.
        if rerunRequested && !Task.isCancelled { await requestRun() }
    }

    /// Waits for the run in progress, and for a refill about to start one, if there are
    /// any. Cancelling the caller cancels both.
    func waitForCurrentRun() async {
        let refill = pendingRefill
        let run = currentRun
        guard refill != nil || run != nil else { return }
        await withTaskCancellationHandler {
            await refill?.value
            await run?.value
        } onCancel: {
            refill?.cancel()
            run?.cancel()
        }
    }

    private func runOnce() async {
        guard isEnabled, session.isConfigured else {
            await status.setPhase(.idle)
            await publishStatus(uploading: false)
            return
        }
        guard localLibrary.hasAnyAccess else {
            await status.setPhase(.noPhotoAccess)
            await publishStatus(uploading: false)
            return
        }
        isRunning = true
        runSignInID = session.signInID
        await status.setError(nil)
        await releaseOrphanedUploads()

        do {
            if needsEnumeration {
                needsEnumeration = false
                await setWorkingPhase(.scanning)
                try await enumerateLibrary()
            }
            await publishStatus(uploading: true)

            // Checksum, dedupe and upload in rounds until the queue stops shrinking, so one
            // kick drains the backlog instead of leaving most of it for the next trigger.
            // Enumeration above is local and runs regardless of the network, so a wait still
            // reports how much is owed.
            while networkWait == nil && !isServerPaused {
                try Task.checkCancellation()
                let before = try await outstandingCount()
                guard before > 0 else { break }

                await setWorkingPhase(.preparing)
                let checksummed = try await computeMissingChecksums()
                let deduped = try await dedupeAgainstServer()
                await status.setPhase(.uploading)
                let queued = try await uploadPending()
                // Both link facets in `facet_links` directly; the timeline hears of it only here.
                // Uploads link theirs as they finish (`record`).
                if checksummed || deduped { remoteLibrary.facetLinksDidChange() }
                await publishStatus(uploading: true)

                // Uploads finish later, so queueing more counts as progress. Once the queue is
                // full, uploads finishing start the next run.
                let after = try await outstandingCount()
                if after >= before && queued == 0 { break }   // stop rather than spin
            }

            // Straight away rather than on the next foreground: the server was reachable a
            // moment ago, and until this runs it shows the photo as it was before the edit.
            if hasQueuedEdits {
                hasQueuedEdits = false
                await remoteLibrary.retryPendingEdits()
            }
        } catch is CancellationError {
            // Leave state as-is; the next kick resumes.
        } catch where networkWait != nil || NetworkMonitor.isConnectivityError(error) {
            Log.sync.info("Sync paused, network unavailable: \(error.localizedDescription, privacy: .public)")
        } catch {
            Log.sync.error("Sync failed: \(error.localizedDescription, privacy: .public)")
            if error as? ImmichError == .unauthorized {
                await confirmCredentialRejected()
            } else {
                await status.setError(error.userMessage)
            }
        }
        isRunning = false
        await status.setPhase(networkWait ?? (uploadsInFlight > 0 ? .uploading : .idle))
        await publishStatus(uploading: false)
    }

    /// Returns rows left `uploading` with no transfer behind them to the queue: the process
    /// was killed between marking a row and handing its body to the daemon, or a transfer's
    /// outcome was never recorded. Nothing selects `uploading` rows for upload, yet they count
    /// as outstanding, so without this they would stay owed forever. Rows whose transfer the
    /// daemon still holds are left alone.
    private func releaseOrphanedUploads() async {
        let inFlight = await uploader.inFlightTickets()
        uploadsInFlight = inFlight.count
        updateRateTicker()
        let live = Set(inFlight.filter { $0.isMotion != true }.map(\.localIdentifier))
        let liveMotions = Set(inFlight.filter { $0.isMotion == true }.map(\.localIdentifier))

        if let writer = try? database.writer() {
            try? await writer.write { db in
                try MotionQueue.releaseOrphans(db, live: liveMotions)
                let uploading = try String.fetchAll(db, sql: "SELECT local_identifier FROM backup_state WHERE state = ?",
                                                    arguments: [BackupStateRecord.State.uploading.rawValue])
                for identifier in uploading where !live.contains(identifier) {
                    try db.execute(sql: "UPDATE backup_state SET state = ? WHERE local_identifier = ?",
                                   arguments: [BackupStateRecord.State.pending.rawValue, identifier])
                }
            }
        }
        await uploader.removeOrphanedBodies()
    }

    /// Items still owing an upload, used to detect progress between rounds.
    private func outstandingCount() async throws -> Int {
        let writer = try database.writer()
        return try await writer.read { db in try BackupQueue.actionableCount(db, now: Date()) }
    }

    /// Step 1: make sure every local asset has a backup_state row, honouring the scope, and
    /// notice uploaded assets edited since their bytes were read.
    private func enumerateLibrary() async throws {
        // Before the fetch, so a photo deleted since is not taken for one that came back.
        let startedAt = Date()
        let fetch = localLibrary.fetchAllAssets()
        var rows: [BackupQueue.LibraryRow] = []
        rows.reserveCapacity(fetch.count)
        fetch.enumerateObjects { asset, _, _ in
            rows.append(BackupQueue.LibraryRow(identifier: asset.localIdentifier,
                                               created: asset.creationDate ?? .distantPast,
                                               modified: asset.modificationDate,
                                               kind: MediaKind(asset)))
        }

        let anchor = scope.anchor
        let writer = try database.writer()
        let result = try await writer.write { db in
            try BackupQueue.applyLibraryScan(db, rows: rows, anchor: anchor, now: startedAt)
        }
        if !result.edited.isEmpty || !result.requeued.isEmpty {
            resolver.invalidate(result.edited + result.requeued)
        }
        if !result.edited.isEmpty {
            Log.sync.info("\(result.edited.count) uploaded assets changed since upload; queueing server updates")
            hasQueuedEdits = true
        }
    }

    /// Current `PHAsset`s by identifier. Not the resolver: it caches for the image pipeline
    /// and can hold an object from before an edit.
    private func freshAssets(_ identifiers: [String]) -> [String: PHAsset] {
        Dictionary(localLibrary.assets(for: identifiers).map { ($0.localIdentifier, $0) },
                   uniquingKeysWith: { first, _ in first })
    }

    /// Step 2: checksum assets we have not hashed yet. Returns whether it linked any facets.
    private func computeMissingChecksums() async throws -> Bool {
        let writer = try database.writer()
        let now = Date().timeIntervalSince1970
        let identifiers = try await writer.read { db in
            try String.fetchAll(db, sql: """
                SELECT local_identifier FROM backup_state
                WHERE checksum_hex IS NULL
                  AND (state = ? OR (state = ? AND next_attempt_at <= ?))
                ORDER BY updated_at ASC
                LIMIT ?
                """, arguments: [BackupStateRecord.State.pending.rawValue,
                                 BackupStateRecord.State.failed.rawValue,
                                 now,
                                 Self.checksumBatchSize])
        }
        guard !identifiers.isEmpty else { return false }

        var linked = false
        let assets = freshAssets(identifiers)
        for identifier in identifiers {
            try Task.checkCancellation()
            guard let asset = assets[identifier] else {
                try await forgetMissing(identifier)
                continue
            }
            do {
                // Read before the bytes, so an edit landing during the read is newer than this.
                let modifiedAt = asset.modificationDate
                let checksum = try await exporter.checksum(asset: asset)
                try await writer.write { db in
                    try db.execute(sql: """
                        UPDATE backup_state
                        SET state = ?, checksum_hex = ?, modified_at = ?, next_attempt_at = 0, updated_at = ?
                        WHERE local_identifier = ?
                        """, arguments: [BackupStateRecord.State.pending.rawValue,
                                         checksum, modifiedAt?.timeIntervalSince1970,
                                         Date().timeIntervalSince1970, identifier])
                    // Link the facets: a server asset with this checksum is the same photo (D5).
                    try Self.upsertLocalFacetLink(db, checksumHex: checksum, localIdentifier: identifier)
                }
                linked = true
            } catch {
                if Task.isCancelled { throw CancellationError() }
                if case LocalAssetExporter.ExportError.noResource = error {
                    // Genuinely nothing to upload.
                    try await mark(identifier, state: .ineligible, error: error.userMessage)
                } else if networkWait == nil, RetryPolicy.kind(of: error) == .item {
                    let cap = RetryPolicy.isPhotoKitError(error) ? BackupQueue.persistentFailureThreshold : nil
                    try await bumpFailure(identifier, error: error.userMessage, ineligibleAfter: cap)
                }
                // Otherwise the row stays pending, and the next run tries again.
            }
        }
        return linked
    }

    /// Step 3: ask the server which checksums it already has. Duplicates are marked uploaded
    /// without transferring anything; accepted non-duplicates move to `deduped` so `uploadPending`
    /// never uploads an un-deduped asset. Returns whether it linked any facets.
    private func dedupeAgainstServer() async throws -> Bool {
        let client = try makeClient()

        let writer = try database.writer()
        let candidates = try await writer.read { db in
            try Row.fetchAll(db, sql: """
                SELECT local_identifier, checksum_hex FROM backup_state
                WHERE state = ? AND checksum_hex IS NOT NULL
                ORDER BY updated_at ASC
                LIMIT ?
                """, arguments: [BackupStateRecord.State.pending.rawValue, Self.checksumBatchSize])
        }
        guard !candidates.isEmpty else { return false }

        let items = candidates.map {
            Immich.BulkUploadCheckItem(id: $0["local_identifier"], checksum: $0["checksum_hex"])
        }
        let requestServerURL = session.baseURL
        let requestStartedAt = ContinuousClock.now
        let response: Immich.BulkUploadCheckResponse
        do {
            response = try await client.bulkUploadCheck(items)
        } catch {
            if ImmichReachabilityStore.isUnreachableError(error) {
                onServerUnreachable?(requestServerURL, requestStartedAt)
            }
            throw error
        }
        onServerReachable?()
        // Signed out while waiting: the cache now belongs to no account, or another one.
        try checkStillWanted()

        var duplicates: [(id: String, assetID: String?)] = []
        var accepted: [String] = []
        var rejectedOther: [(id: String, reason: String?)] = []

        for result in response.results {
            if result.action == "reject" {
                guard result.reason == "duplicate" else {
                    rejectedOther.append((result.id, result.reason))
                    continue
                }

                // Immich reports assets in its trash as duplicates too, and a copy waiting to be
                // purged is not a backup (it would also make the local copy a Free Up Space
                // candidate, D18). This device still has the photo and backup is on, so the server
                // copy is taken out of the trash. If that fails the photo stays pending.
                if result.isTrashed == true {
                    guard let assetID = result.assetId else { continue }   // the upload settles it
                    // Its photo may have been deleted meanwhile, and the copy trashed with it.
                    guard try await writer.read({ db in
                        try BackupStateRecord.filter(sql: "local_identifier = ?", arguments: [result.id]).fetchCount(db) > 0
                    }) else { continue }
                    do {
                        try await remoteLibrary.restoreFromTrash(ids: [assetID], client: client)
                    } catch {
                        try checkStillWanted()
                        Log.sync.info("Couldn't restore trashed duplicate \(result.id, privacy: .public): \(error.localizedDescription, privacy: .public)")
                        continue
                    }
                }
                duplicates.append((result.id, result.assetId))
            } else if result.action == "accept" {
                accepted.append(result.id)
            }
        }

        guard !duplicates.isEmpty || !accepted.isEmpty || !rejectedOther.isEmpty else { return false }
        try checkStillWanted()

        let now = Date().timeIntervalSince1970
        let linked = try await writer.write { db -> Bool in
            var didLink = false
            for entry in duplicates {
                try db.execute(sql: """
                    UPDATE backup_state
                    SET state = ?, last_error = NULL, next_attempt_at = 0, retry_count = 0, updated_at = ?
                    WHERE local_identifier = ?
                    """, arguments: [BackupStateRecord.State.uploaded.rawValue, now, entry.id])
                // No row: the photo was deleted while the server was being asked.
                if let assetID = entry.assetID, db.changesCount > 0 {
                    try RemoteLibraryService.forgetDeletion(db, of: assetID)
                    try db.execute(sql: """
                        UPDATE facet_links SET immich_id = ?
                        WHERE local_identifier = ?
                        """, arguments: [assetID, entry.id])
                    didLink = true
                }
            }
            for id in accepted {
                try db.execute(sql: """
                    UPDATE backup_state
                    SET state = ?, last_error = NULL, updated_at = ?
                    WHERE local_identifier = ?
                    """, arguments: [BackupStateRecord.State.deduped.rawValue, now, id])
            }
            for entry in rejectedOther {
                try db.execute(sql: """
                    UPDATE backup_state
                    SET state = ?, last_error = ?, updated_at = ?
                    WHERE local_identifier = ?
                    """, arguments: [BackupStateRecord.State.ineligible.rawValue,
                                     entry.reason ?? "Rejected by server", now, entry.id])
            }
            return didLink
        }
        return linked
    }

    /// Every wait in a run can outlast the sign-in it began under, or the user's wish for backup.
    private func checkStillWanted() throws {
        try Task.checkCancellation()
        guard isEnabled, runSignInID == nil || session.signInID == runSignInID else { throw CancellationError() }
    }

    /// Step 4: hand what is left to the upload daemon, within the queue's bounds. Returns how
    /// many it queued.
    private func uploadPending() async throws -> Int {
        let client = try makeClient()

        let inFlight = await uploader.inFlightTickets()
        uploadsInFlight = inFlight.count
        let room = Self.maxQueuedUploads - inFlight.count
        guard room > 0 else { return 0 }
        var queuedBytes = inFlight.reduce(Int64(0)) { $0 + $1.byteCount }
        let live = Set(inFlight.map(\.key))

        let writer = try database.writer()
        let pending = try await writer.read { db in
            try BackupQueue.uploadCandidates(db, now: Date(), limit: room)
        }

        var queued = 0
        let assets = freshAssets(pending)
        for identifier in pending where !live.contains(identifier) {
            try Task.checkCancellation()
            // Stop the round rather than fail the rest of it one by one; `kick` reports the wait.
            guard networkWait == nil, !isServerPaused else { break }
            guard queuedBytes < Self.maxQueuedBytes || (queued == 0 && inFlight.isEmpty) else { break }
            guard let asset = assets[identifier] else {
                try await forgetMissing(identifier)
                continue
            }
            if let bytes = try await enqueueUpload(asset: asset, identifier: identifier, client: client) {
                queued += 1
                queuedBytes += bytes
            }
            await publishStatus(uploading: true)
        }

        // Live Photo videos take whatever room the stills leave. More are looked at than fit,
        // because the server turns out to have some of them already.
        guard queued < room else { return queued }
        let motions = try await writer.write { db in
            try MotionQueue.settleFromCache(db)
            return try MotionQueue.candidates(db, now: Date(), limit: Self.motionBatchSize)
        }
        let motionAssets = freshAssets(motions)
        for identifier in motions where !live.contains("motion:" + identifier) {
            try Task.checkCancellation()
            guard queued < room, networkWait == nil, !isServerPaused else { break }
            guard queuedBytes < Self.maxQueuedBytes || (queued == 0 && inFlight.isEmpty) else { break }
            guard let asset = motionAssets[identifier], MediaKind(asset) == .livePhoto else {
                // Deleted, or no longer a Live Photo. The scan adds it back if that changes.
                try await writer.write { db in try MotionQueue.forget(db, identifier) }
                continue
            }
            if let bytes = try await enqueueMotion(asset: asset, identifier: identifier, client: client) {
                queued += 1
                queuedBytes += bytes
            }
            await publishStatus(uploading: true)
        }
        return queued
    }

    /// Queues a Live Photo's video, unless the server turns out to have one for it already.
    /// Returns the video's size once queued; `recordMotion` links it when it lands. Throws only
    /// for trouble that every other video would meet too, such as an unreachable server.
    private func enqueueMotion(asset: PHAsset, identifier: String, client: ImmichClient) async throws -> Int64? {
        do {
            let writer = try database.writer()
            guard let stillID = try await remoteLibrary.immichID(forLocalIdentifier: identifier) else { return nil }
            if let motionID = try await writer.read({ db in try MotionQueue.entry(db, identifier)?.motionID }) {
                try await linkMotion(motionID, stillID: stillID, identifier: identifier, client: client, signInID: runSignInID)
                return nil
            }

            // Asked rather than read from the cache, which `settleFromCache` has already tried:
            // the still may have been paired since the last sync, by the official app or by
            // the server itself.
            let still = try await client.assetInfo(id: stillID)
            try checkStillWanted()
            if still.livePhotoVideoId != nil {
                try await writer.write { db in
                    try MotionQueue.markDone(db, identifier, motionID: nil, now: Date())
                }
                return nil
            }
            guard still.isTrashed != true else { throw ImmichError.rejected("The photo is in Immich’s trash.") }

            guard try await writer.write({ db in try MotionQueue.markUploading(db, identifier, now: Date()) })
            else { return nil }
            let modifiedBeforeExport = asset.modificationDate
            let export = try await exporter.exportMotion(asset: asset)
            defer { try? FileManager.default.removeItem(at: export.fileURL) }
            return try await enqueue(export, identifier: identifier, deviceAssetID: identifier + "/motion",
                                     isMotion: true, modifiedBeforeExport: modifiedBeforeExport, client: client)
        } catch LocalAssetExporter.ExportError.noResource {
            await updateMotion { db in
                try MotionQueue.markUnavailable(db, identifier, error: "This Live Photo has no video.", now: Date())
            }
        } catch let error as CancellationError {
            throw error
        } catch {
            try checkStillWanted()
            if await settleMotionFailure(identifier, error: error) != .item { throw error }
        }
        return nil
    }

    /// Does nothing if `signInID` is given and is no longer the current one.
    private func updateMotion(of signInID: String? = nil, _ change: @escaping @Sendable (Database) throws -> Void) async {
        do {
            try await database.writer().write { [session] db in
                guard signInID == nil || signInID == session.signInID else { return }
                try change(db)
            }
        } catch {
            Log.sync.error("Couldn't update a Live Photo's backup state: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Pairs a video on the server with its still. The video's id is stored first, so an
    /// interruption here costs another link request rather than another upload.
    private func linkMotion(_ motionID: String, stillID: String, identifier: String,
                            client: ImmichClient, signInID: String?) async throws {
        await updateMotion(of: signInID) { db in try MotionQueue.markOwed(db, identifier, motionID: motionID, now: Date()) }
        do {
            try await remoteLibrary.linkMotion(motionID, stillID: stillID, client: client)
        } catch where RetryPolicy.kind(of: error) == .item {
            // The server may no longer have that video; start over from the file.
            await updateMotion(of: signInID) { db in try MotionQueue.markOwed(db, identifier, motionID: nil, now: Date()) }
            throw error
        }
        await updateMotion(of: signInID) { db in try MotionQueue.markDone(db, identifier, motionID: motionID, now: Date()) }
    }

    /// The video's half of `settleFailure`.
    @discardableResult
    private func settleMotionFailure(_ identifier: String, error: Error) async -> RetryPolicy.FailureKind {
        var kind = RetryPolicy.kind(of: error)
        if networkWait != nil, kind == .item { kind = .transient }
        switch kind {
        case .transient, .authentication:
            await updateMotion { db in
                try MotionQueue.markOwed(db, identifier, motionID: try MotionQueue.entry(db, identifier)?.motionID,
                                         now: Date())
            }
            if kind == .authentication { await confirmCredentialRejected() }
        case .item:
            let cap = RetryPolicy.isPhotoKitError(error) ? BackupQueue.persistentFailureThreshold : nil
            let message = error.localizedDescription
            await updateMotion { db in
                try MotionQueue.recordFailure(db, identifier, error: message, now: Date(), unavailableAfter: cap)
            }
        }
        return kind
    }

    /// Records a video that reached the server, and links it to its still.
    private func recordMotion(_ response: Immich.UploadResponse, ticket: BackgroundUploader.Ticket) async {
        let identifier = ticket.localIdentifier
        do {
            let writer = try database.writer()
            // An edit made meanwhile may have sent its own video with its new still. This one
            // is out of date then, and must not be linked over it.
            let state = try await writer.read { db in try MotionQueue.entry(db, identifier)?.state }
            guard state == .uploading else {
                if state == nil, response.status == "created" {
                    // The photo was deleted meanwhile, and nothing else would ever remove this.
                    try await writer.write { db in try RemoteLibraryService.noteDeleted(db, response.id) }
                    try? await remoteLibrary.sendDeletions()
                }
                return
            }
            let motionID = response.id
            guard let stillID = try await remoteLibrary.immichID(forLocalIdentifier: identifier) else {
                await updateMotion(of: ticket.signInID) { db in try MotionQueue.markOwed(db, identifier, motionID: motionID, now: Date()) }
                return
            }
            let client = try makeClient()
            if Self.needsTrashCheck(response) {
                try await remoteLibrary.ensureLive(immichID: motionID, client: client)
            }
            guard isFromCurrentSignIn(ticket) else { return await release(ticket) }
            try await linkMotion(motionID, stillID: stillID, identifier: identifier, client: client, signInID: ticket.signInID)
            await queueReconcileIfEdited(identifier: identifier, immichID: stillID,
                                         since: ticket.modifiedBeforeExport)
            serverPause.reset()
            clearServerPause()
            Log.sync.info("Uploaded \(ticket.filename, privacy: .public) (\(ticket.byteCount) bytes)")
        } catch {
            Log.sync.error("Couldn't link \(ticket.filename, privacy: .public): \(error.localizedDescription, privacy: .public)")
            guard isFromCurrentSignIn(ticket) else { return await release(ticket) }
            await settleMotionFailure(identifier, error: error)
        }
    }

    /// Exports the original, writes its multipart body and queues it. Returns the original's
    /// size once queued; the outcome arrives later, in `record`.
    private func enqueueUpload(asset: PHAsset, identifier: String,
                               client: ImmichClient) async throws -> Int64? {
        do {
            try await mark(identifier, state: .uploading, error: nil)
            let modifiedBeforeExport = asset.modificationDate
            let export = try await exporter.export(asset: asset)
            defer { try? FileManager.default.removeItem(at: export.fileURL) }
            return try await enqueue(export, identifier: identifier, deviceAssetID: identifier,
                                     isMotion: false, modifiedBeforeExport: modifiedBeforeExport, client: client)
        } catch let error as CancellationError {
            throw error   // left `uploading`, which the next run returns to the queue
        } catch {
            // PhotoKit reports a cancelled export as a failure of the photo.
            try checkStillWanted()
            if case LocalAssetExporter.ExportError.noResource = error {
                try? await mark(identifier, state: .ineligible, error: error.userMessage)
            } else {
                await settleFailure(identifier, error: error)
            }
        }
        return nil
    }

    /// Writes an exported file's multipart body and hands it to the upload daemon.
    private func enqueue(_ export: LocalAssetExporter.Export, identifier: String, deviceAssetID: String,
                         isMotion: Bool, modifiedBeforeExport: Date?, client: ImmichClient) async throws -> Int64? {
        let signInID = runSignInID
        let (unrestricted, bodyURL) = try await client.makeUploadRequest(
            fileURL: export.fileURL,
            deviceAssetId: deviceAssetID,
            deviceId: session.deviceID,
            fileCreatedAt: export.createdAt,
            fileModifiedAt: export.modifiedAt,
            filename: export.filename,
            checksumHex: export.sha1Hex,
            isHidden: isMotion,
            bodyDirectory: BackgroundUploader.bodyDirectory)
        // Per request as well as checked between items: a switch from Wi-Fi to mobile data
        // can happen while the transfer waits in the daemon.
        var request = unrestricted
        request.allowsExpensiveNetworkAccess = allowsCellular

        let ticket = BackgroundUploader.Ticket(localIdentifier: identifier,
                                               checksumHex: export.sha1Hex,
                                               filename: export.filename,
                                               byteCount: export.byteCount,
                                               bodyFilename: bodyURL.lastPathComponent,
                                               modifiedBeforeExport: modifiedBeforeExport,
                                               isMotion: isMotion ? true : nil,
                                               signInID: signInID)
        let uploadServerURL = session.baseURL
        let uploadStartedAt = ContinuousClock.now
        do {
            // Deleted while exporting, so with no transfer yet for the delete to cancel.
            guard try await database.writer().read({ db in
                isMotion
                    ? try MotionQueue.entry(db, identifier)?.state == .uploading
                    : try BackupStateRecord.filter(sql: "local_identifier = ? AND state = 'uploading'",
                                                   arguments: [identifier]).fetchCount(db) > 0
            }) else {
                try? FileManager.default.removeItem(at: bodyURL)
                return nil
            }
            // Signed out while exporting: the request carries the old credential.
            try checkStillWanted()
            // Signed in again since the run began: the request may pair one sign-in's credential
            // with another's server.
            guard signInID != nil, session.signInID == signInID else { throw CancellationError() }
            try uploader.enqueue(request, bodyURL: bodyURL, ticket: ticket)
        } catch {
            try? FileManager.default.removeItem(at: bodyURL)
            throw error
        }
        enqueuedUploads[ticket.key] = (uploadServerURL, uploadStartedAt)
        uploadsInFlight += 1
        updateRateTicker()
        return export.byteCount
    }

    /// Records how one upload ended. Runs in whichever process hears of it, which may be one
    /// iOS launched in the background for the purpose, long after the upload was queued.
    func record(_ outcome: BackgroundUploader.Outcome) async {
        let ticket = outcome.ticket
        let identifier = ticket.localIdentifier

        guard isFromCurrentSignIn(ticket) else {
            // The current sign-in may be uploading the same photo by now.
            if enqueuedUploads[ticket.key] == nil { await release(ticket) }
            await finishRecording(refill: true)
            return
        }
        let enqueued = enqueuedUploads.removeValue(forKey: ticket.key)
        if ticket.isMotion != true, await settleDeletedPhoto(outcome) { return }
        var refill = true
        switch outcome.result {
        case let .success(response) where ticket.isMotion == true:
            onServerReachable?()
            await recordMotion(response, ticket: ticket)
        case let .success(response):
            onServerReachable?()
            do {
                // "duplicate" is success too: the server already had these bytes, but possibly
                // in its trash, which is no backup.
                if Self.needsTrashCheck(response) {
                    do {
                        try await remoteLibrary.ensureLive(immichID: response.id, client: try makeClient())
                    } catch {
                        Log.sync.info("Couldn't check \(ticket.filename, privacy: .public)'s server copy: \(error.localizedDescription, privacy: .public)")
                        await release(ticket)
                        await finishRecording(refill: false)
                        return
                    }
                }
                guard isFromCurrentSignIn(ticket) else {
                    await release(ticket)
                    await finishRecording(refill: true)
                    return
                }
                let writer = try database.writer()
                let isRecorded = try await writer.write { [session] db -> Bool in
                    // Signing out wipes the cache, perhaps since the check above.
                    guard ticket.signInID == nil || ticket.signInID == session.signInID else { return false }
                    guard try !RemoteLibraryService.claimDeletedUpload(db, localIdentifier: identifier,
                                                                       response: response) else { return false }
                    try RemoteLibraryService.forgetDeletion(db, of: response.id)
                    try Self.markUploaded(db, ticket)
                    try db.execute(sql: """
                        INSERT INTO facet_links (checksum_hex, local_identifier, immich_id)
                        VALUES (?, ?, ?)
                        ON CONFLICT(checksum_hex) DO UPDATE SET
                            local_identifier = excluded.local_identifier,
                            immich_id = excluded.immich_id
                        """, arguments: [ticket.checksumHex, identifier, response.id])
                    return true
                }
                guard isRecorded else {
                    await release(ticket)
                    try? await remoteLibrary.sendDeletions()
                    await finishRecording(refill: true)
                    return
                }
                noteLinksChanged()
                await queueReconcileIfEdited(identifier: identifier, immichID: response.id,
                                             since: ticket.modifiedBeforeExport)
                serverPause.reset()
                clearServerPause()
                Log.sync.info("Uploaded \(ticket.filename, privacy: .public) (\(ticket.byteCount) bytes)")
            } catch {
                // Left `uploading`; the next run returns it to the queue and the server's
                // duplicate check settles it without a second transfer.
                Log.sync.error("Couldn't record upload of \(ticket.filename, privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        case let .failure(error):
            if ImmichReachabilityStore.isUnreachableError(error), let enqueued {
                onServerUnreachable?(enqueued.serverURL, enqueued.startedAt)
            }
            let kind = ticket.isMotion == true
                ? await settleMotionFailure(identifier, error: error)
                : await settleFailure(identifier, error: error)
            let cancelled = (error as? URLError)?.code == .cancelled
            if cancelled || NetworkMonitor.isConnectivityError(error) || networkWait != nil {
                // Resumes as soon as the network allows.
            } else if Self.warrantsServerPause(error) {
                // Something answered but did not take it; it is asked again after a pause.
                pauseForServer()
                refill = false
            } else if kind != .transient {
                refill = false
            }
        }

        await finishRecording(refill: refill)
    }

    /// An upload can end after the user has signed out, or in to another account, which its
    /// outcome says nothing about: neither that the photo is backed up nor that it was refused.
    private func isFromCurrentSignIn(_ ticket: BackgroundUploader.Ticket) -> Bool {
        ticket.signInID == nil || ticket.signInID == session.signInID
    }

    /// Returns the photo to the queue, unless something has moved it on since. If the account is
    /// the same after all, the server's duplicate check settles it without a second transfer.
    private func release(_ ticket: BackgroundUploader.Ticket) async {
        let identifier = ticket.localIdentifier
        let isMotion = ticket.isMotion == true
        do {
            try await database.writer().write { db in
                try db.execute(sql: isMotion
                    ? "UPDATE live_photo_motion SET state = 'owed' WHERE local_identifier = ? AND state = 'uploading'"
                    : "UPDATE backup_state SET state = 'pending' WHERE local_identifier = ? AND state = 'uploading'",
                               arguments: [identifier])
            }
        } catch {
            Log.sync.error("Couldn't requeue an upload: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Handles the outcome of an upload whose photo has since been deleted. Returns whether it was.
    private func settleDeletedPhoto(_ outcome: BackgroundUploader.Outcome) async -> Bool {
        let identifier = outcome.ticket.localIdentifier
        let response = try? outcome.result.get()
        guard let writer = try? database.writer(),
              (try? await writer.write({ db in
                  try RemoteLibraryService.claimDeletedUpload(db, localIdentifier: identifier, response: response)
              })) == true else { return false }
        // Queued already, so a failure here only delays it.
        try? await remoteLibrary.sendDeletions()
        await finishRecording(refill: true)
        return true
    }

    /// The common end of `record`, however the upload ended.
    private func finishRecording(refill: Bool) async {
        uploadsInFlight = max(0, uploadsInFlight - 1)
        updateRateTicker()
        // Refill the queue, without waiting: on a background relaunch the uploader holds the
        // system's completion handler until this returns, and a run can take minutes. Not
        // after a failure the network does not explain, which would send a server that is
        // refusing uploads straight through the queue; the next completion or kick retries it.
        if refill { scheduleRefill() }
        if uploadsInFlight == 0 && !isRunning && pendingRefill == nil {
            await status.setPhase(networkWait ?? .idle)
        }
        await publishStatus(uploading: false)
    }

    static func warrantsServerPause(_ error: Error) -> Bool {
        guard RetryPolicy.kind(of: error) == .transient else { return false }
        switch error as? ImmichError {
        case .http, .notImmich: return true
        default: return false
        }
    }

    /// Whether an upload the server accepted needs its asset checked for being in the trash.
    static func needsTrashCheck(_ response: Immich.UploadResponse) -> Bool {
        response.status == "duplicate"
    }

    private func makeClient() throws -> ImmichClient {
        guard let baseURL = session.baseURL else { throw ImmichError.notConfigured }
        return ImmichClient(baseURL: baseURL, credentialProvider: { [session] in session.credential })
    }

    private static let refillDelay = Duration.seconds(1)

    /// Starts a run to top the queue up after an upload finishes. In the foreground it waits a
    /// moment first, so that uploads finishing close together share one run, and one dedupe
    /// request to the server, rather than each starting its own. In the background it starts
    /// at once: iOS may suspend the app as soon as the outcomes it woke it for are recorded.
    private func scheduleRefill() {
        guard pendingRefill == nil else { return }
        pendingRefill = Task {
            let active = await MainActor.run { UIApplication.shared.applicationState == .active }
            if active { try? await Task.sleep(for: Self.refillDelay) }
            pendingRefill = nil
            guard !Task.isCancelled else { return }
            await requestRun()
        }
    }

    /// While the daemon holds uploads, that is what the status reports. Each refill run
    /// passes through these steps briefly, and showing them would flash them between every
    /// upload finishing and the next.
    private func setWorkingPhase(_ phase: BackupStatusStore.Phase) async {
        await status.setPhase(uploadsInFlight > 0 ? .uploading : phase)
    }

    /// Uploads finish one at a time, and each `facetLinksDidChange` makes the timeline merge
    /// the links again, so a burst of completions is reported once.
    private func noteLinksChanged() {
        guard linksNotice == nil else { return }
        linksNotice = Task {
            try? await Task.sleep(for: .seconds(2))
            remoteLibrary.facetLinksDidChange()
            linksNotice = nil
        }
    }

    /// Feeds the info bar's rate while the daemon holds uploads and the app is running to see.
    private func updateRateTicker() {
        if uploadsInFlight > 0 {
            guard rateTicker == nil else { return }
            rateTicker = Task { [status, meter = uploader.meter] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    await status.setUploadRate(meter.bytesPerSecond())
                }
            }
        } else {
            rateTicker?.cancel()
            rateTicker = nil
        }
    }

    /// Catches an edit made while the upload was in flight, such as a rotation from the viewer.
    ///
    /// The export was taken before the edit, so the server now holds the old rendition. The
    /// edit itself had no server leg to run — the asset was not linked yet — and an uploaded
    /// asset is never uploaded again, so without this the two copies would stay different for
    /// good. Checked only after the link is written: an edit from then on finds the link and
    /// updates the server itself (`PhotoActionService.rotateOne`).
    ///
    /// Never throws: the upload itself succeeded, and failing it here would send it round again.
    private func queueReconcileIfEdited(identifier: String, immichID: String,
                                        since baseline: Date?) async {
        // Fetched afresh: the resolver's cached `PHAsset` is a snapshot from before the edit.
        guard let current = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil)
                .firstObject,
              let modified = current.modificationDate,
              baseline.map({ modified > $0 }) ?? true else { return }

        Log.sync.info("\(identifier, privacy: .public) changed during its upload; queueing a server update")
        do {
            try await remoteLibrary.enqueueLocalReconcile(localIdentifier: identifier, immichID: immichID,
                                                          mediaKind: AssetStub(current).kind)
            hasQueuedEdits = true
            // So the library scan does not queue the same edit again.
            let writer = try database.writer()
            try await writer.write { db in
                try db.execute(sql: "UPDATE backup_state SET modified_at = ? WHERE local_identifier = ?",
                               arguments: [modified.timeIntervalSince1970, identifier])
            }
        } catch {
            Log.sync.error("Couldn't queue a server update: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: - State helpers

    private static func upsertLocalFacetLink(_ db: Database, checksumHex: String,
                                             localIdentifier: String) throws {
        try db.execute(sql: """
            INSERT INTO facet_links (checksum_hex, local_identifier, immich_id)
            VALUES (?, ?, NULL)
            ON CONFLICT(checksum_hex) DO UPDATE SET local_identifier = excluded.local_identifier
            """, arguments: [checksumHex, localIdentifier])
    }

    private static func markUploaded(_ db: Database, _ ticket: BackgroundUploader.Ticket) throws {
        // Without a date the row keeps the one it has.
        try db.execute(sql: """
            UPDATE backup_state
            SET state = 'uploaded', checksum_hex = ?, modified_at = COALESCE(?, modified_at),
                last_error = NULL, next_attempt_at = 0, retry_count = 0, updated_at = ?
            WHERE local_identifier = ?
            """, arguments: [ticket.checksumHex, ticket.modifiedBeforeExport?.timeIntervalSince1970,
                             Date().timeIntervalSince1970, ticket.localIdentifier])
    }

    private func mark(_ identifier: String,
                      state: BackupStateRecord.State,
                      error: String?,
                      checksum: String? = nil,
                      modifiedAt: Date? = nil) async throws {
        let writer = try database.writer()
        let now = Date().timeIntervalSince1970
        try await writer.write { db in
            var clauses = ["state = ?", "last_error = ?", "updated_at = ?"]
            var arguments: [DatabaseValueConvertible?] = [state.rawValue, error, now]
            if let checksum {
                clauses.append("checksum_hex = ?")
                arguments.append(checksum)
            }
            switch state {
            case .uploaded:
                clauses.append("next_attempt_at = 0")
                clauses.append("retry_count = 0")
                if let modifiedAt {
                    clauses.append("modified_at = ?")
                    arguments.append(modifiedAt.timeIntervalSince1970)
                }
            case .pending:
                clauses.append("next_attempt_at = 0")
            default:
                break
            }
            arguments.append(identifier)
            try db.execute(sql: "UPDATE backup_state SET \(clauses.joined(separator: ", ")) WHERE local_identifier = ?",
                           arguments: StatementArguments(arguments))
        }
    }

    /// Drops a queued photo the library no longer has. That can be temporary: access narrowed to
    /// some photos, or iCloud Photos still loading. The scan queues it again if it comes back.
    private func forgetMissing(_ identifier: String) async throws {
        try await database.writer().write { db in
            try db.execute(sql: "DELETE FROM backup_state WHERE local_identifier = ?", arguments: [identifier])
            try db.execute(sql: "UPDATE facet_links SET local_identifier = NULL WHERE local_identifier = ?",
                           arguments: [identifier])
            try db.execute(sql: "DELETE FROM facet_links WHERE local_identifier IS NULL AND immich_id IS NULL")
        }
    }

    private func bumpFailure(_ identifier: String, error: String,
                             ineligibleAfter: Int? = nil) async throws {
        let writer = try database.writer()
        try await writer.write { db in
            try BackupQueue.recordFailure(db, identifier: identifier, error: error, now: Date(),
                                          ineligibleAfter: ineligibleAfter)
        }
    }

    /// Returns a failed upload to the queue, counting it against the item only when it is the
    /// item's fault. Returns how the failure was classified.
    @discardableResult
    private func settleFailure(_ identifier: String, error: Error) async -> RetryPolicy.FailureKind {
        var kind = RetryPolicy.kind(of: error)
        // Not this item's fault while the network is unavailable.
        if networkWait != nil, kind == .item { kind = .transient }
        switch kind {
        case .transient:
            try? await mark(identifier, state: .pending, error: nil)
        case .authentication:
            try? await mark(identifier, state: .pending, error: nil)
            await confirmCredentialRejected()
        case .item:
            let cap = RetryPolicy.isPhotoKitError(error) ? BackupQueue.persistentFailureThreshold : nil
            try? await bumpFailure(identifier, error: error.localizedDescription, ineligibleAfter: cap)
        }
        return kind
    }

    /// Expires the session only if the server refuses the credential it holds now.
    ///
    /// An upload carries the credential it was queued with, possibly in an earlier process, so its
    /// 401 can arrive after the user has signed in again. It can also be a 403, from an API key
    /// that may not upload but is otherwise fine.
    private func confirmCredentialRejected() async {
        let signInID = session.signInID
        if let credentialCheck, credentialCheck.signInID == signInID { return await credentialCheck.task.value }
        let check = Task { await checkCredential() }
        credentialCheck = (signInID, check)
        await check.value
        if credentialCheck?.task == check { credentialCheck = nil }
    }

    private func checkCredential() async {
        guard let (baseURL, credential) = session.connection else { return }
        do {
            _ = try await ImmichClient(baseURL: baseURL, credentialProvider: { credential }).me()
            guard session.credential == credential else { return }
            await status.setError("Immich refused an upload. Check that your account or API key may add photos.")
        } catch ImmichError.unauthorized {
            session.markExpired(ifCredentialMatches: credential)
        } catch {
            // Unknown until the server answers; the next upload asks again.
        }
    }

    /// Recomputes the badge count (requirement 14). Callers outside a run, such as Settings
    /// refreshing its counts, cannot end one: `uploading` holds while a run is active, the
    /// daemon holds uploads, or a refill is about to start.
    func publishStatus(uploading: Bool) async {
        let uploading = uploading || isRunning || uploadsInFlight > 0 || pendingRefill != nil
        let enabled = isEnabled
        var remaining = 0
        var failed = 0
        var retrying = 0
        if let writer = try? database.writer() {
            (remaining, failed, retrying) = (try? await writer.read { db in
                try BackupQueue.counts(db)
            }) ?? (0, 0, 0)
        }
        await status.update(remaining: remaining, uploading: uploading, enabled: enabled,
                            failed: failed, retrying: retrying)
    }

    // MARK: - Background scheduling (D12)

    /// Connects this engine to the identifiers the app delegate registered at launch, and to
    /// the uploader's outcomes.
    nonisolated func connectBackgroundHandler() {
        uploader.setHandler { outcome in await self.record(outcome) }
        BackgroundTaskRegistrar.setHandler(for: Self.backgroundTaskIdentifier) { task in
            guard let task = task as? BGProcessingTask else { return task.setTaskCompleted(success: false) }
            Task { await self.handleBackgroundTask(task) }
        }
        BackgroundTaskRegistrar.setHandler(for: Self.refreshTaskIdentifier) { task in
            guard let task = task as? BGAppRefreshTask else { return task.setTaskCompleted(success: false) }
            Task { await self.handleRefreshTask(task) }
        }
        BackgroundTaskRegistrar.setHandler(for: Self.backUpNowTaskIdentifier) { task in
            guard let task = task as? BGContinuedProcessingTask else { return task.setTaskCompleted(success: false) }
            Task { await self.handleBackUpNow(task) }
        }
    }

    /// Queues both kinds of wake-up: a processing task for the long work of draining a
    /// backlog, which iOS tends to grant overnight, and an app refresh for the short, more
    /// frequent wakes that queue photos taken since.
    nonisolated func scheduleBackgroundTask() {
        guard isEnabled else { return }

        let processing = BGProcessingTaskRequest(identifier: Self.backgroundTaskIdentifier)
        processing.requiresNetworkConnectivity = true
        processing.requiresExternalPower = false
        submit(processing)

        let refresh = BGAppRefreshTaskRequest(identifier: Self.refreshTaskIdentifier)
        refresh.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        submit(refresh)
    }

    private nonisolated func submit(_ request: BGTaskRequest) {
        // Submitting an unregistered identifier raises an Objective-C exception that Swift
        // cannot catch, which aborts the process. Never submit unless registration succeeded.
        guard BackgroundTaskRegistrar.canSubmit(request.identifier) else { return }
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            Log.sync.debug("Background task \(request.identifier, privacy: .public) not scheduled: \(error.localizedDescription, privacy: .public)")
        }
    }

    func handleBackgroundTask(_ task: BGProcessingTask) async {
        scheduleBackgroundTask()   // always leave a successor queued

        // Reuses this same background window for D22's pending-edit retries rather than
        // registering a second BGTaskScheduler identifier for what is, in practice, a much
        // smaller and rarer queue than the upload backlog this task already exists for.
        let expired = OSAllocatedUnfairLock(initialState: false)
        let work = Task {
            await kick()
            while currentRun != nil && !Task.isCancelled {
                await waitForCurrentRun()
            }
            if !Task.isCancelled {
                await remoteLibrary.retryPendingEdits()
            }
        }
        task.expirationHandler = {
            expired.withLock { $0 = true }
            work.cancel()
        }
        await work.value
        let didExpire = expired.withLock { $0 }
        task.setTaskCompleted(success: !didExpire)
    }

    /// About 30 seconds: enough to find new photos and queue the first few, which the daemon
    /// then uploads after the app is suspended again.
    func handleRefreshTask(_ task: BGAppRefreshTask) async {
        scheduleBackgroundTask()
        let expired = OSAllocatedUnfairLock(initialState: false)
        let work = Task {
            await kick()
            while currentRun != nil && !Task.isCancelled {
                await waitForCurrentRun()
            }
        }
        task.expirationHandler = {
            expired.withLock { $0 = true }
            work.cancel()
        }
        await work.value
        let didExpire = expired.withLock { $0 }
        task.setTaskCompleted(success: !didExpire)
    }

    // MARK: - Back Up Now

    /// Settings' "Back Up Now". A continued-processing task starts in the foreground and keeps
    /// going if the user leaves the app, with progress in a system Live Activity, so a first
    /// backup of a large library does not depend on the app staying on screen. Falls back to
    /// an ordinary foreground run when the system will not take the task.
    nonisolated func backUpNow(remaining: Int) {
        let identifier = Self.backUpNowTaskIdentifier
        guard BackgroundTaskRegistrar.canSubmit(identifier) else {
            Task { await resetFailures(); await kick() }
            return
        }
        let request = BGContinuedProcessingTaskRequest(identifier: identifier,
                                                       title: "Backing up to Immich",
                                                       subtitle: Self.remainingText(remaining))
        // The user is waiting on this now; a queued start at some later moment would read as
        // the button doing nothing.
        request.strategy = .fail
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            Log.sync.info("Back Up Now not accepted: \(error.localizedDescription, privacy: .public)")
            Task { await resetFailures(); await kick() }
        }
    }

    func handleBackUpNow(_ task: BGContinuedProcessingTask) async {
        await resetFailures()
        let work = Task { await drain(reportingTo: task) }
        task.expirationHandler = { work.cancel() }
        let finished = await work.value
        task.setTaskCompleted(success: finished)
    }

    /// Runs until nothing is owed, or until nothing is moving: no run going, no uploads in the
    /// daemon, and nothing finished since the last look. Polls rather than awaiting each run,
    /// because the system's progress UI offers to cancel a task whose progress stalls, and one
    /// run can spend minutes hashing before the count moves.
    private func drain(reportingTo task: BGContinuedProcessingTask) async -> Bool {
        if localLibrary.hasAnyAccess {
            do {
                try await enumerateLibrary()
                needsEnumeration = false
            } catch {
                needsEnumeration = true
            }
        } else {
            needsEnumeration = true
        }

        var total = max((try? await outstandingCount()) ?? 0, 1)
        task.progress.totalUnitCount = Int64(total)
        var lastRemaining = Int.max
        var spawnedRun: Task<Void, Never>?
        defer {
            spawnedRun?.cancel()
            if Task.isCancelled { currentRun?.cancel() }
        }

        while !Task.isCancelled {
            if currentRun == nil {
                spawnedRun = Task { await requestRun() }
            }
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { break }

            let remaining = (try? await outstandingCount()) ?? 0
            if remaining > total {
                total = remaining
                task.progress.totalUnitCount = Int64(total)
            }
            task.progress.completedUnitCount = Int64(min(max(total - remaining, 0), total))
            task.updateTitle(task.title, subtitle: Self.remainingText(remaining))
            if remaining == 0 { return true }
            if currentRun == nil && uploadsInFlight == 0 && pendingRefill == nil && !isServerPaused
                && remaining >= lastRemaining {
                return false
            }
            lastRemaining = remaining
        }
        // The user cancelled from the Live Activity. Uploads already in the daemon carry on.
        currentRun?.cancel()
        return false
    }

    private nonisolated static func remainingText(_ remaining: Int) -> String {
        remaining == 0 ? "All backed up" : "\(remaining) to go"
    }
}
