import Foundation
import Network

/// Observes network/VPN interface and route changes (including Tailscale coming up or down
/// while Wi-Fi stays satisfied) so the unreachable banner can recover automatically.
protocol NetworkPathWatching: AnyObject {
    func start(onPathChange: @escaping @Sendable () -> Void)
    func stop()
}

/// Default `NWPathMonitor`-backed watcher. Started only while the server is known unreachable
/// so online operation and launch (D19) pay nothing. `start` is idempotent so an active
/// baseline signature is never discarded while waiting for a VPN route to settle.
final class LiveNetworkPathWatcher: NetworkPathWatching, @unchecked Sendable {
    private let lock = NSLock()
    private var monitor: NWPathMonitor?
    private var lastSignature: PathSignature?

    private struct PathSignature: Equatable {
        let status: NWPath.Status
        let isExpensive: Bool
        let usesOtherInterface: Bool
        let interfaceNames: [String]
        let gatewayDescriptions: [String]
    }

    deinit {
        stop()
    }

    func start(onPathChange: @escaping @Sendable () -> Void) {
        let newMonitor: NWPathMonitor? = lock.withLock {
            guard monitor == nil else { return nil }
            let created = NWPathMonitor()
            monitor = created
            lastSignature = nil
            return created
        }
        guard let newMonitor else { return }

        newMonitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let signature = PathSignature(
                status: path.status,
                isExpensive: path.isExpensive,
                usesOtherInterface: path.usesInterfaceType(.other),
                interfaceNames: path.availableInterfaces.map(\.name).sorted(),
                gatewayDescriptions: path.gateways.map(\.debugDescription).sorted()
            )
            let shouldNotify: Bool = self.lock.withLock {
                guard self.monitor === newMonitor else { return false }
                let previous = self.lastSignature
                self.lastSignature = signature
                // The first callback establishes the baseline; only subsequent changes (e.g.
                // Tailscale connecting or Wi-Fi returning) warrant a reconnect probe.
                guard let previous, previous != signature else { return false }
                return path.status == .satisfied
            }
            if shouldNotify {
                onPathChange()
            }
        }
        newMonitor.start(queue: DispatchQueue(label: "dev.biscuittin.immich-reachability", qos: .utility))
    }

    func stop() {
        let old: NWPathMonitor? = lock.withLock {
            let current = monitor
            monitor = nil
            lastSignature = nil
            return current
        }
        old?.cancel()
    }
}

/// Tracks whether the configured Immich server is currently reachable and drives the top
/// connection banner on the timeline and partner grids.
///
/// Construction performs no I/O and starts no network monitor (D19).
@MainActor
final class ImmichReachabilityStore: ObservableObject {

    enum State: Equatable {
        case reachable
        case unreachable
        case checking
    }

    @Published private(set) var state: State = .reachable
    @Published private(set) var isDismissed: Bool = false
    /// Incremented whenever the server transitions back to `.reachable`, so visible grids can
    /// immediately re-request any blank remote thumbnails that failed while offline.
    @Published private(set) var recoveryGeneration: Int = 0

    /// Lock-guarded mirror of offline status and last proven server response time, allowing
    /// high-frequency callers like `RemoteImageFetcher` to record successes and failures off-main
    /// without spawning main-actor `Task`s or touching Keychain on steady-state hot paths (§14).
    private final class AtomicTracking: @unchecked Sendable {
        private let lock = NSLock()
        private var isOffline = false
        private var lastReachableAt: ContinuousClock.Instant?

        func recordSuccess(at now: ContinuousClock.Instant) -> Bool {
            lock.withLock {
                if let existing = lastReachableAt {
                    if now > existing { lastReachableAt = now }
                } else {
                    lastReachableAt = now
                }
                return isOffline
            }
        }

        /// Returns `true` only if the failure is fresh and the store is not already offline,
        /// avoiding redundant main-actor hops while scrolling uncached tiles offline.
        func shouldForwardFailure(startedAt: ContinuousClock.Instant) -> Bool {
            lock.withLock {
                guard !isOffline else { return false }
                if let lastReachableAt, startedAt < lastReachableAt { return false }
                return true
            }
        }

        func setOffline(_ offline: Bool) {
            lock.withLock { isOffline = offline }
        }

        func isStaleFailure(startedAt: ContinuousClock.Instant) -> Bool {
            lock.withLock {
                guard let lastReachableAt else { return false }
                return startedAt < lastReachableAt
            }
        }

        func reset() {
            lock.withLock {
                isOffline = false
                lastReachableAt = nil
            }
        }
    }

    private let session: ImmichAuthSession
    private let pathWatcher: NetworkPathWatching
    private let autoRetryDebounce: Duration
    private let autoRetryBackoff: [Duration]
    private let minimumFailureCheckDuration: Duration
    private let isConfiguredProvider: () -> Bool
    private let sessionStateProvider: () -> ImmichAuthSession.State
    private let serverURLProvider: () -> URL?
    private let tracking = AtomicTracking()

    private var probeAction: (@Sendable (URL) async -> Bool)?
    private var onRecovered: (@MainActor () -> Void)?
    private var retryTask: Task<Void, Never>?
    private var isUserRetryInFlight = false
    private var pathRetryTask: Task<Void, Never>?
    private var autoRetryAttempt = 0
    private var sessionObserver: NSObjectProtocol?
    private var generation: UInt64 = 0

    init(session: ImmichAuthSession,
         pathWatcher: NetworkPathWatching = LiveNetworkPathWatcher(),
         autoRetryDebounce: Duration = .milliseconds(600),
         autoRetryBackoff: [Duration] = [.seconds(2), .seconds(5), .seconds(15)],
         minimumFailureCheckDuration: Duration = .milliseconds(350),
         isConfiguredProvider: (() -> Bool)? = nil,
         sessionStateProvider: (() -> ImmichAuthSession.State)? = nil,
         serverURLProvider: (() -> URL?)? = nil) {
        self.session = session
        self.pathWatcher = pathWatcher
        self.autoRetryDebounce = autoRetryDebounce
        self.autoRetryBackoff = autoRetryBackoff
        self.minimumFailureCheckDuration = minimumFailureCheckDuration
        // Default uses `session.state` (an in-memory lock-protected enum, no Keychain read)
        // plus `session.baseURL` (UserDefaults), avoiding `SecItemCopyMatching` on hot UI paths.
        self.isConfiguredProvider = isConfiguredProvider ?? {
            if case .signedIn = session.state { return session.baseURL != nil }
            return false
        }
        self.sessionStateProvider = sessionStateProvider ?? { session.state }
        self.serverURLProvider = serverURLProvider ?? { session.baseURL }

        sessionObserver = NotificationCenter.default.addObserver(
            forName: ImmichAuthSession.stateDidChangeNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSessionStateChange()
            }
        }
    }

    deinit {
        retryTask?.cancel()
        pathRetryTask?.cancel()
        pathWatcher.stop()
        if let sessionObserver {
            NotificationCenter.default.removeObserver(sessionObserver)
        }
    }

    /// Connects the post-recovery hook (and an optional custom probe for tests) after
    /// `AppEnvironment` finishes assembling its object graph.
    func configure(probe: (@Sendable (URL) async -> Bool)? = nil,
                   onRecovered: @escaping @MainActor () -> Void) {
        self.probeAction = probe
        self.onRecovered = onRecovered
    }

    /// Host shown in the banner (e.g. `immich.tailnet.ts.net` or `photos.local:2283`).
    var displayHost: String? {
        serverURLProvider().map(ImmichServerInfo.displayHost(for:))
    }

    /// True when the top unreachable banner should be shown. Cheap state checks run first so
    /// steady-state online UI updates never touch session state.
    var showsBanner: Bool {
        guard !isDismissed, state == .unreachable || state == .checking else { return false }
        return isEligible
    }

    /// True when a configured, non-expired Immich session is active.
    private var isEligible: Bool {
        isConfiguredProvider() && sessionStateProvider() != .expired
    }

    // MARK: - Reporting from network callers

    /// Fast-path success reporter safe to call from any thread (e.g. every remote thumbnail load).
    /// Updates the last-reachable timestamp under a tiny lock and only hops to `MainActor` if the
    /// store is currently offline.
    nonisolated func recordNetworkSuccess(triggerRecovery: Bool = true) {
        let wasOffline = tracking.recordSuccess(at: .now)
        guard wasOffline else { return }
        Task { @MainActor [weak self] in
            self?.reportReachable(triggerRecovery: triggerRecovery)
        }
    }

    /// Fast-path failure reporter safe to call from any thread. Drops redundant reports while
    /// already offline or stale reports from before the last server response without allocating
    /// a main-actor `Task`.
    nonisolated func recordNetworkFailure(forServerURL serverURL: URL?,
                                          startedAt: ContinuousClock.Instant = .now) {
        guard tracking.shouldForwardFailure(startedAt: startedAt) else { return }
        Task { @MainActor [weak self] in
            self?.reportUnreachable(forServerURL: serverURL, startedAt: startedAt)
        }
    }

    /// Marks the server unreachable if `serverURL` still matches the active session and the
    /// failing request did not start before the server was already proven reachable.
    func reportUnreachable(forServerURL serverURL: URL?,
                           startedAt: ContinuousClock.Instant = .now) {
        // Cheap state checks first: while already offline or actively checking, ignore background
        // failure reports without touching session providers.
        guard state == .reachable else { return }
        guard !tracking.isStaleFailure(startedAt: startedAt) else { return }
        guard isEligible else { return }
        if let serverURL, let current = serverURLProvider(), serverURL != current { return }

        state = .unreachable
        autoRetryAttempt = 0
        tracking.setOffline(true)
        startWatchingNetworkPath()
        Log.device("immich", "Server marked unreachable (\(displayHost ?? "unknown"))")
    }

    /// Marks the server reachable again, clearing the banner, prompting grids to reload uncached
    /// thumbnails, and optionally running `onRecovered` (metadata sync + upload kick).
    func reportReachable(triggerRecovery: Bool = true) {
        _ = tracking.recordSuccess(at: .now)
        let wasOffline = state != .reachable
        if wasOffline {
            generation &+= 1
            retryTask?.cancel()
            retryTask = nil
            isUserRetryInFlight = false
            pathRetryTask?.cancel()
            pathRetryTask = nil
            autoRetryAttempt = 0
            pathWatcher.stop()
            tracking.setOffline(false)
            state = .reachable
            isDismissed = false
            recoveryGeneration &+= 1
            Log.device("immich", "Server reachable again (\(displayHost ?? "unknown"))")
            if triggerRecovery {
                onRecovered?()
            }
        } else if isDismissed {
            isDismissed = false
        }
    }

    // MARK: - User and lifecycle actions

    /// Hides the banner for the rest of the current outage (until foreground, pull-to-refresh,
    /// or a subsequent outage after recovery).
    func dismiss() {
        guard state == .unreachable || state == .checking else { return }
        isDismissed = true
    }

    /// Re-enables banner display on foreground or pull-to-refresh so a still-offline server
    /// does not stay hidden indefinitely.
    func resetDismissal() {
        isDismissed = false
    }

    /// User tapped "Retry" in the banner. Shows the checking state immediately and probes the
    /// server; on success, clears the banner and triggers sync + thumbnail reload.
    func retry() {
        runProbe(userInitiated: true)
    }

    // MARK: - Error classification

    /// Errors that indicate the server could not be reached (VPN off, DNS failure, timeout,
    /// connection refused, offline) rather than an HTTP/auth/decoding error.
    nonisolated static func isUnreachableError(_ error: Error) -> Bool {
        if case ImmichError.unreachable = error { return true }
        if NetworkMonitor.isConnectivityError(error) { return true }
        // `ImmichClient` maps transport failures to `ImmichError.unreachable`; this `URLError`
        // check catches raw `URLSession` errors surfaced by `BackgroundUploader` outcomes.
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                 .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed,
                 .internationalRoamingOff, .callIsActive:
                return true
            default:
                return false
            }
        }
        return false
    }

    // MARK: - Internals

    private func handleSessionStateChange() {
        // Signing out, forgetting the server, or hitting a 401 (which has its own nav-bar
        // "Sign In" indicator) clears any unreachable banner and cancels in-flight probes.
        generation &+= 1
        retryTask?.cancel()
        retryTask = nil
        isUserRetryInFlight = false
        pathRetryTask?.cancel()
        pathRetryTask = nil
        autoRetryAttempt = 0
        pathWatcher.stop()
        tracking.reset()
        state = .reachable
        isDismissed = false
    }

    private func startWatchingNetworkPath() {
        pathWatcher.start { [weak self] in
            Task { @MainActor [weak self] in
                self?.handleNetworkPathChange()
            }
        }
    }

    private func handleNetworkPathChange() {
        guard state == .unreachable, isEligible else { return }
        // Each new path change starts a fresh bounded retry sequence so a VPN tunnel whose
        // interface appears before its routes settle can still recover cleanly.
        autoRetryAttempt = 0
        scheduleAutoRetry(after: autoRetryDebounce)
    }

    private func scheduleAutoRetry(after delay: Duration) {
        guard state == .unreachable, isEligible else { return }
        pathRetryTask?.cancel()
        pathRetryTask = Task { [weak self] in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            guard !Task.isCancelled else { return }
            self?.runProbe(userInitiated: false)
        }
    }

    private func runProbe(userInitiated: Bool) {
        guard isEligible, let baseURL = serverURLProvider() else { return }

        if retryTask != nil {
            if userInitiated && !isUserRetryInFlight {
                // Upgrade an in-flight silent background probe so the user gets immediate
                // checking feedback when they tap Retry.
                retryTask?.cancel()
                retryTask = nil
            } else {
                return
            }
        }

        if userInitiated {
            pathRetryTask?.cancel()
            pathRetryTask = nil
            isDismissed = false
            state = .checking
        }
        isUserRetryInFlight = userInitiated

        let probe = probeAction ?? Self.defaultProbe
        let currentGeneration = generation
        let minDuration = userInitiated ? minimumFailureCheckDuration : .zero
        let startedAt = ContinuousClock.now

        retryTask = Task { [weak self] in
            let reachable = await probe(baseURL)
            if !reachable, minDuration > .zero {
                let elapsed = ContinuousClock.now - startedAt
                if elapsed < minDuration {
                    try? await Task.sleep(for: minDuration - elapsed)
                }
            }
            guard let self, !Task.isCancelled, self.generation == currentGeneration else { return }
            self.retryTask = nil
            self.isUserRetryInFlight = false

            guard self.isEligible else {
                self.handleSessionStateChange()
                return
            }

            if reachable {
                self.reportReachable(triggerRecovery: true)
            } else {
                self.state = .unreachable
                self.tracking.setOffline(true)
                // Watcher is already running and idempotent — do not reset its baseline.
                if !userInitiated, self.autoRetryAttempt < self.autoRetryBackoff.count {
                    let delay = self.autoRetryBackoff[self.autoRetryAttempt]
                    self.autoRetryAttempt += 1
                    self.scheduleAutoRetry(after: delay)
                }
            }
        }
    }

    /// Lightweight unauthenticated ping so reconnect checks finish in milliseconds instead of
    /// waiting for a full sync stream.
    private static let defaultProbe: @Sendable (URL) async -> Bool = { baseURL in
        let client = ImmichClient(baseURL: baseURL, credentialProvider: { nil })
        do {
            let ping = try await client.ping()
            return ping.res == "pong"
        } catch {
            return false
        }
    }
}
