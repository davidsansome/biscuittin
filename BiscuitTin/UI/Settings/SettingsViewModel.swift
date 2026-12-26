import Foundation

/// Backs the settings form (requirement 13, DESIGN.md §13.4).
///
/// Sign-in runs as a cancellable background task with inline progress; the rest of the app
/// stays usable throughout, including during the initial full sync (§14 P5).
@MainActor
final class SettingsViewModel: ObservableObject {

    @Published private(set) var serverURL: URL?
    @Published private(set) var email: String
    @Published var showsSignInFlow = false

    @Published private(set) var state: ImmichAuthSession.State
    @Published private(set) var isWorking = false
    @Published private(set) var isWorkCancellable = false
    @Published private(set) var statusMessage: String?
    @Published private(set) var errorMessage: String?
    @Published private(set) var syncProgress: SyncProgress?
    @Published private(set) var lastSyncDate: Date?

    private let session: ImmichAuthSession
    private let remoteLibrary: RemoteLibraryService
    private let timelineStore: TimelineStore
    private let imageCache: RemoteImageFetcher
    private let syncEngine: SyncEngine
    private let photoActions: PhotoActionService
    private let settings: AppSettings
    private let localLibrary: LocalLibraryService
    private let reachability: ImmichReachabilityStore?
    let backupStatus: BackupStatusStore
    private var activeTask: Task<Void, Never>?
    private var activeWorkID = UUID()

    // MARK: - Sync (requirement 14, D17)

    @Published var showsScopePrompt = false
    @Published private(set) var syncEnabled = false
    @Published private(set) var syncScope: SyncScope = .all
    @Published private(set) var syncAllowsCellular = false
    @Published private(set) var outOfScopeCount = 0

    // MARK: - Free up space (D18, M8)

    @Published private(set) var freeUpSpacePlan = FreeUpSpacePlan()
    @Published var showsFreeUpSpaceConfirmation = false

    init(session: ImmichAuthSession,
         remoteLibrary: RemoteLibraryService,
         timelineStore: TimelineStore,
         imageCache: RemoteImageFetcher,
         syncEngine: SyncEngine,
         settings: AppSettings,
         backupStatus: BackupStatusStore,
         photoActions: PhotoActionService,
         localLibrary: LocalLibraryService,
         reachability: ImmichReachabilityStore? = nil) {
        self.session = session
        self.remoteLibrary = remoteLibrary
        self.timelineStore = timelineStore
        self.imageCache = imageCache
        self.syncEngine = syncEngine
        self.photoActions = photoActions
        self.settings = settings
        self.backupStatus = backupStatus
        self.localLibrary = localLibrary
        self.reachability = reachability
        self.syncEnabled = settings.syncEnabled
        self.syncScope = settings.syncScope
        self.syncAllowsCellular = settings.syncAllowsCellular
        self.serverURL = session.baseURL
        self.email = session.email ?? ""
        self.state = session.state
        // The cursor lives in SQLite behind an actor, so it is read after init rather than
        // blocking the form's first render.
        Task { [weak self] in
            let date = await remoteLibrary.lastSyncDate()
            self?.lastSyncDate = date
        }
    }

    var isSignedIn: Bool {
        if case .signedIn = state { return true }
        return false
    }

    var serverVersion: String? {
        if case let .signedIn(_, version) = state { return version }
        return nil
    }

    var isExpired: Bool { state == .expired }

    var accountDescription: String {
        session.usesAPIKey ? "\(email) (API key)" : email
    }

    // MARK: - Actions

    func makeSignInFlowModel() -> SignInFlowModel {
        SignInFlowModel(
            session: session,
            asksForBackupScope: !settings.hasChosenSyncScope,
            countLocalItems: { [localLibrary] in
                // PHFetchResult.count is a query, not free on a large library.
                await Task.detached { localLibrary.fetchAllAssets().count }.value
            },
            onSignedIn: { [weak self] in self?.didSignIn() },
            onBackupChosen: { [weak self] scope in
                if let scope { self?.chooseScope(scope) } else { self?.cancelScopePrompt() }
            })
    }

    private func beginWork(status: String?, cancellable: Bool) -> UUID {
        activeTask?.cancel()
        activeTask = nil
        let id = UUID()
        activeWorkID = id
        isWorking = true
        isWorkCancellable = cancellable
        statusMessage = status
        errorMessage = nil
        return id
    }

    private func finishWork(_ id: UUID) {
        guard activeWorkID == id else { return }
        activeTask = nil
        statusMessage = nil
        isWorking = false
        isWorkCancellable = false
    }

    /// The flow has stored a credential; catalogue the library while the user carries on.
    private func didSignIn() {
        state = session.state
        serverURL = session.baseURL
        email = session.email ?? ""
        let workID = beginWork(status: "Downloading library details…", cancellable: true)

        activeTask = Task { [weak self] in
            guard let self else { return }
            defer { self.finishWork(workID) }
            let serverURL = self.session.baseURL
            let startedAt = ContinuousClock.now
            let wasOffline = self.reachability?.state != .reachable
            do {
                if let owner = self.session.cacheOwner,
                   try await self.remoteLibrary.claimCache(for: owner) {
                    self.imageCache.clearCache()
                }
                let didSync = try await self.remoteLibrary.syncStream(reset: true) { progress in
                    Task { @MainActor [weak self] in
                        guard let self, self.activeWorkID == workID else { return }
                        self.syncProgress = progress
                    }
                }

                // No explicit timeline refresh here. `syncStream` already yields on the remote
                // change stream, and `TimelineStore` coalesces those into one rebuild. Calling
                // `refresh()` as well raced that delivery — the stream's yield arrived after the
                // refresh had run, re-arming the coalescer and costing a second full rebuild of
                // the whole library for no change in the result.
                guard !Task.isCancelled, self.activeWorkID == workID else { return }
                if didSync {
                    self.reachability?.reportReachable(triggerRecovery: false)
                    if wasOffline { await self.syncEngine.kick() }
                }
                self.lastSyncDate = await self.remoteLibrary.lastSyncDate()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.activeWorkID == workID else { return }
                if ImmichReachabilityStore.isUnreachableError(error) {
                    self.reachability?.reportUnreachable(forServerURL: serverURL, startedAt: startedAt)
                }
                self.state = self.session.state
                self.errorMessage = error.userMessage
            }
        }
    }

    func cancelWork() {
        guard isWorkCancellable else { return }
        activeTask?.cancel()
        activeTask = nil
        activeWorkID = UUID()
        isWorking = false
        isWorkCancellable = false
        statusMessage = nil
    }

    /// Also drops the server's assets: without a credential their images cannot be fetched, so
    /// keeping them would fill the grid with photos that open black. Assets with a local copy
    /// stay, shown from the device library.
    func signOut() {
        let workID = beginWork(status: "Signing out…", cancellable: false)
        session.revokeOnServer()
        session.signOut()
        stopBackup()
        state = session.state
        syncProgress = nil
        lastSyncDate = nil
        // Holds the services rather than this model: closing Settings must not leave it half done.
        activeTask = Task { [weak self, syncEngine, remoteLibrary, imageCache] in
            // Queued uploads carry the credential just signed out of, and would otherwise finish.
            await syncEngine.stopForSignOut()
            try? await remoteLibrary.wipeCache()
            imageCache.clearCache()
            self?.finishWork(workID)
        }
    }

    /// Removes cached server metadata and thumbnails without touching the device library.
    func removeServerData() {
        guard !isWorking else { return }
        let workID = beginWork(status: "Removing server data…", cancellable: false)
        session.revokeOnServer()
        session.forgetServer()
        stopBackup()
        state = session.state
        serverURL = nil
        syncProgress = nil
        lastSyncDate = nil
        activeTask = Task { [weak self, syncEngine, remoteLibrary, imageCache, timelineStore] in
            await syncEngine.stopForSignOut()
            try? await remoteLibrary.wipeCache()
            imageCache.clearCache()
            await timelineStore.refresh()
            self?.finishWork(workID)
        }
    }

    private func stopBackup() {
        syncEngine.disableForSignOut()
        syncEnabled = false
        syncScope = .all
        outOfScopeCount = 0
    }

    /// Toggling on asks for a scope first, unless one was chosen previously (D17).
    func setSyncEnabled(_ enabled: Bool) {
        guard enabled else {
            syncEnabled = false
            Task { await syncEngine.setEnabled(false, scope: nil) }
            return
        }
        guard settings.hasChosenSyncScope else {
            showsScopePrompt = true
            return
        }
        syncEnabled = true
        Task { await syncEngine.setEnabled(true, scope: nil) }
    }

    /// Keeps backing up with a system progress indicator if the user leaves the app.
    func backUpNow() {
        syncEngine.backUpNow(remaining: backupStatus.remainingCount)
    }

    func setSyncAllowsCellular(_ allowed: Bool) {
        syncAllowsCellular = allowed
        Task { await syncEngine.setAllowsCellular(allowed) }
    }

    func chooseScope(_ scope: SyncScope) {
        showsScopePrompt = false
        syncScope = scope
        syncEnabled = true
        Task { [weak self] in
            guard let self else { return }
            await self.syncEngine.setEnabled(true, scope: scope)
            self.outOfScopeCount = await self.syncEngine.outOfScopeCount()
        }
    }

    func cancelScopePrompt() {
        showsScopePrompt = false
        syncEnabled = false
    }

    /// One-way upgrade to backing up everything (D17).
    func upgradeScopeToAll() {
        Task { [weak self] in
            guard let self else { return }
            await self.syncEngine.upgradeScopeToAll()
            self.syncScope = .all
            self.outOfScopeCount = 0
        }
    }

    func refreshSyncStatus() {
        Task { [weak self] in
            guard let self else { return }
            self.outOfScopeCount = await self.syncEngine.outOfScopeCount()
            await self.syncEngine.publishStatus(uploading: false)
            self.freeUpSpacePlan = await self.photoActions.freeUpSpacePlan()
        }
    }

    /// Deletes local copies of assets verified to exist on the server (D18).
    func performFreeUpSpace() {
        guard !isWorking else { return }
        let plan = freeUpSpacePlan
        showsFreeUpSpaceConfirmation = false
        guard !plan.isEmpty else { return }

        let workID = beginWork(status: "Freeing up space…", cancellable: false)
        activeTask = Task { [weak self] in
            guard let self else { return }
            defer { self.finishWork(workID) }
            let outcome = await self.photoActions.freeUpSpace(plan)
            self.state = self.session.state
            if let error = outcome.firstError {
                self.errorMessage = error.userMessage
            }
            self.freeUpSpacePlan = await self.photoActions.freeUpSpacePlan()
        }
    }

    func refreshNow() {
        guard !isWorking else { return }
        let workID = beginWork(status: "Refreshing…", cancellable: true)
        activeTask = Task { [weak self] in
            guard let self else { return }
            defer { self.finishWork(workID) }
            let serverURL = self.session.baseURL
            let startedAt = ContinuousClock.now
            let wasOffline = self.reachability?.state != .reachable
            do {
                let didSync = try await self.remoteLibrary.syncStream(reset: false)
                guard !Task.isCancelled, self.activeWorkID == workID else { return }
                if didSync {
                    self.reachability?.reportReachable(triggerRecovery: false)
                    if wasOffline { await self.syncEngine.kick() }
                }
                self.lastSyncDate = await self.remoteLibrary.lastSyncDate()
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, self.activeWorkID == workID else { return }
                if ImmichReachabilityStore.isUnreachableError(error) {
                    self.reachability?.reportUnreachable(forServerURL: serverURL, startedAt: startedAt)
                }
                // A 401 has already marked the session expired; show the re-sign-in row.
                self.state = self.session.state
                self.errorMessage = error.userMessage
            }
        }
    }
}
