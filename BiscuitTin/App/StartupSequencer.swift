import Foundation
import Photos
import UIKit

/// Orders the work that happens *after* the first frame is on screen (DESIGN.md D19).
///
/// The launch path is: paint the boot-cache snapshot → first frame → this sequencer runs, in
/// priority order: PhotoKit authorization, live index, then (M5) remote delta sync and (M6)
/// the upload engine. Nothing here may run before the grid has rendered.
@MainActor
final class StartupSequencer: ObservableObject {

    enum Phase: Equatable {
        case waitingForFirstFrame
        case requestingAccess
        case buildingIndex
        case ready
        case accessDenied
    }

    @Published private(set) var phase: Phase = .waitingForFirstFrame
    @Published private(set) var authorizationStatus: PHAuthorizationStatus = .notDetermined

    private let localLibrary: LocalLibraryService
    private let timelineStore: TimelineStore
    private let remoteLibrary: RemoteLibraryService
    private let session: ImmichAuthSession
    private let syncEngine: SyncEngine
    private let searchIndexer: SearchIndexer
    private let reachability: ImmichReachabilityStore?
    private var hasStarted = false
    /// The launch sequence runs its own remote sync; a scene activation before that would be
    /// a second one racing it.
    private var hasRunStartupSync = false

    init(localLibrary: LocalLibraryService,
         timelineStore: TimelineStore,
         remoteLibrary: RemoteLibraryService,
         session: ImmichAuthSession,
         syncEngine: SyncEngine,
         searchIndexer: SearchIndexer,
         reachability: ImmichReachabilityStore? = nil) {
        self.localLibrary = localLibrary
        self.timelineStore = timelineStore
        self.remoteLibrary = remoteLibrary
        self.session = session
        self.syncEngine = syncEngine
        self.searchIndexer = searchIndexer
        self.reachability = reachability
        self.authorizationStatus = localLibrary.authorizationStatus
    }

    /// Called by the grid once its first frame has actually been presented.
    func firstFrameDidRender() {
        guard !hasStarted else { return }
        hasStarted = true
        Log.perf.info("First frame rendered; starting deferred init")

        Task { await runStartupSequence() }
    }

    private func runStartupSequence() async {
        phase = .requestingAccess
        let status = await localLibrary.requestAccess()
        authorizationStatus = status

        guard status == .authorized || status == .limited else {
            phase = .accessDenied
            // Publish an authoritative index anyway: a configured server may still have photos
            // to show, and a stale boot cache must stop showing local ones we can't read.
            await timelineStore.startLive()
            await runRemoteSync()
            hasRunStartupSync = true
            return
        }

        phase = .buildingIndex
        await timelineStore.startLive()
        phase = .ready

        await runRemoteSync()
        hasRunStartupSync = true

        // Upload sync runs last: it is the lowest-priority work and must never delay the
        // grid or the metadata refresh (§14 P6).
        await syncEngine.publishStatus(uploading: false)
        syncEngine.scheduleBackgroundTask()
        await syncEngine.kick()

        // Search indexing is the lowest-priority work in the app (§19.2): it runs only once
        // the grid is up, remote metadata is current, and uploads have been kicked off.
        await searchIndexer.run()
    }

    /// Catches up with the server after the first frame. Failures are logged, never surfaced
    /// as a blocking error — the grid is already usable from cached metadata (§15 offline).
    ///
    /// `syncStream` reports hard deletes as explicit events in the same call (D9), so unlike the
    /// old paged delta sync this is the whole catch-up — no separate reconciliation sweep needed.
    /// Once that succeeds — proof the network round-trip actually works right now — this also
    /// drains any edit left behind by a previous offline failure (D22).
    private func runRemoteSync() async {
        guard session.isConfigured else { return }
        let serverURL = session.baseURL
        let startedAt = ContinuousClock.now
        let didSync: Bool
        do {
            didSync = try await remoteLibrary.syncStream(reset: false)
        } catch is CancellationError {
            return
        } catch {
            if ImmichReachabilityStore.isUnreachableError(error) {
                reachability?.reportUnreachable(forServerURL: serverURL, startedAt: startedAt)
            }
            Log.immich.error("Sync failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        guard didSync else { return }
        // `syncStream` just completed, so no need to trigger another sync via `onRecovered`;
        // uploads are kicked separately by launch/foreground/recoverAfterReconnect.
        reachability?.reportReachable(triggerRecovery: false)
        await remoteLibrary.retryPendingEdits()
    }

    /// Foreground refresh, so returning to the app picks up server-side changes.
    func sceneDidBecomeActive() {
        reachability?.resetDismissal()
        guard hasRunStartupSync else { return }
        Task {
            await runRemoteSync()
            await syncEngine.kick()
        }
    }

    /// Runs a metadata catch-up and resumes queued uploads once the server becomes reachable
    /// again (e.g. after Tailscale reconnects or the user taps Retry on the banner).
    func recoverAfterReconnect() {
        guard hasRunStartupSync else { return }
        Task {
            await runRemoteSync()
            await syncEngine.kick()
        }
    }

    /// Pull-to-refresh on the grid (D9). Cheap enough to call directly now that a sync is a
    /// bounded delta fetch rather than a full page-through of the library.
    func pullToRefresh() async {
        guard hasStarted else { return }
        let wasOffline = reachability?.state != .reachable
        reachability?.resetDismissal()
        if session.isConfigured {
            // `syncStream` yields on `remoteLibrary.changes`, which `TimelineStore` observes and
            // patches/rebuilds from directly. Calling `timelineStore.refresh()` right after would
            // race that stream and trigger a second full rebuild.
            await runRemoteSync()
            if wasOffline, reachability?.state == .reachable {
                await syncEngine.kick()
            }
        } else {
            await timelineStore.refresh()
        }
    }

    /// Pull-to-refresh on a partner's library (§22): the same sync, without rebuilding the
    /// user's own timeline, which a partner's screen does not show.
    func pullToRefreshPartners() async {
        guard hasStarted else { return }
        reachability?.resetDismissal()
        await runRemoteSync()
    }

    /// Re-checks authorization after the user returns from the Settings app.
    func refreshAuthorization() {
        let status = localLibrary.authorizationStatus
        guard status != authorizationStatus else { return }
        let hadAccess = authorizationStatus == .authorized || authorizationStatus == .limited
        let hasAccess = status == .authorized || status == .limited
        authorizationStatus = status

        if hasAccess && !hadAccess {
            phase = .buildingIndex
            Task {
                await timelineStore.startLive()
                phase = .ready
                await syncEngine.publishStatus(uploading: false)
                syncEngine.scheduleBackgroundTask()
                await syncEngine.kick()
                await searchIndexer.run()
            }
        } else if !hasAccess && hadAccess {
            phase = .accessDenied
            Task {
                await timelineStore.refresh()
            }
        } else if hasAccess {
            // e.g. limited -> authorized: pick up newly exposed assets.
            Task {
                await timelineStore.refresh()
                await syncEngine.kick()
            }
        }
    }

    /// Scene moved to the background: make sure the freshest index survives to next launch.
    func sceneDidEnterBackground() {
        let cacheGrant = BackgroundTimeGrant()
        let cacheWork = Task { [timelineStore] in await timelineStore.writeBootCache() }
        cacheGrant.begin(name: "Write boot cache") { cacheWork.cancel() }
        Task {
            await cacheWork.value
            cacheGrant.end()
        }
        finishBackupRunInBackground()
    }

    /// Asks for the short grace period iOS gives an app that has just left the screen, so the
    /// original being exported and hashed is handed to the upload daemon instead of being
    /// abandoned when the app is suspended. Anything already handed over needs no help.
    private func finishBackupRunInBackground() {
        let grant = BackgroundTimeGrant()
        let work = Task { [syncEngine] in await syncEngine.waitForCurrentRun() }
        grant.begin(name: "Finish backup step") { work.cancel() }
        Task {
            await work.value
            grant.end()
        }
    }
}

/// One `beginBackgroundTask` grant, ended exactly once whichever of finishing or expiring
/// comes first.
@MainActor
private final class BackgroundTimeGrant {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    func begin(name: String, onExpiry: @escaping @Sendable () -> Void) {
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated {
                onExpiry()
                self?.end()
            }
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
