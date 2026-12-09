import Combine
import UIKit
import XCTest
@testable import BiscuitTin

final class ImmichReachabilityTests: XCTestCase {

    private final class MockPathWatcher: NetworkPathWatching, @unchecked Sendable {
        private let lock = NSLock()
        private(set) var startCount = 0
        private(set) var stopCount = 0
        private var handler: (@Sendable () -> Void)?

        var isRunning: Bool {
            lock.withLock { handler != nil }
        }

        func start(onPathChange: @escaping @Sendable () -> Void) {
            lock.withLock {
                startCount += 1
                handler = onPathChange
            }
        }

        func stop() {
            lock.withLock {
                stopCount += 1
                handler = nil
            }
        }

        func simulatePathChange() {
            let callback = lock.withLock { handler }
            callback?()
        }
    }

    @MainActor
    private func makeStore(
        configured: @escaping () -> Bool = { true },
        sessionState: @escaping () -> ImmichAuthSession.State = {
            .signedIn(email: "dave@example.com", serverVersion: "v3.1.0")
        },
        serverURL: @escaping () -> URL? = { URL(string: "https://immich.tailnet.ts.net")! },
        watcher: MockPathWatcher = MockPathWatcher(),
        autoRetryBackoff: [Duration] = [.zero, .zero]
    ) -> (store: ImmichReachabilityStore, session: ImmichAuthSession, watcher: MockPathWatcher) {
        let defaults = UserDefaults(suiteName: "reachability-tests-\(UUID())")!
        let session = ImmichAuthSession(defaults: defaults)
        let store = ImmichReachabilityStore(
            session: session,
            pathWatcher: watcher,
            autoRetryDebounce: .zero,
            autoRetryBackoff: autoRetryBackoff,
            minimumFailureCheckDuration: .zero,
            isConfiguredProvider: configured,
            sessionStateProvider: sessionState,
            serverURLProvider: serverURL
        )
        return (store, session, watcher)
    }

    /// Waits deterministically for `store.$state` to emit `expected` without relying on `Task.yield`.
    @MainActor
    private func expectState(
        _ expected: ImmichReachabilityStore.State,
        on store: ImmichReachabilityStore,
        afterFirst: Bool = false
    ) -> (XCTestExpectation, AnyCancellable) {
        let exp = expectation(description: "state becomes \(expected)")
        var fulfilled = false
        let publisher = afterFirst ? store.$state.dropFirst().eraseToAnyPublisher() : store.$state.eraseToAnyPublisher()
        let cancellable = publisher.sink { value in
            if value == expected, !fulfilled {
                fulfilled = true
                exp.fulfill()
            }
        }
        return (exp, cancellable)
    }

    // MARK: - State transitions

    @MainActor
    func testUnreachableIgnoredWhenSignedOut() {
        let (store, _, watcher) = makeStore(configured: { false }, sessionState: { .signedOut })

        store.reportUnreachable(forServerURL: URL(string: "https://immich.tailnet.ts.net"))

        XCTAssertEqual(store.state, .reachable)
        XCTAssertFalse(store.showsBanner)
        XCTAssertFalse(watcher.isRunning)
    }

    @MainActor
    func testUnreachableIgnoredWhenSessionExpired() {
        let (store, _, watcher) = makeStore(configured: { true }, sessionState: { .expired })

        store.reportUnreachable(forServerURL: URL(string: "https://immich.tailnet.ts.net"))

        XCTAssertEqual(store.state, .reachable)
        XCTAssertFalse(store.showsBanner)
        XCTAssertFalse(watcher.isRunning)
    }

    @MainActor
    func testReportUnreachableShowsBannerAndStartsPathWatcher() {
        let url = URL(string: "http://photos.tailnet.ts.net:2283")!
        let (store, _, watcher) = makeStore(serverURL: { url })

        store.reportUnreachable(forServerURL: url)

        XCTAssertEqual(store.state, .unreachable)
        XCTAssertTrue(store.showsBanner)
        XCTAssertEqual(store.displayHost, "photos.tailnet.ts.net:2283")
        XCTAssertTrue(watcher.isRunning)
    }

    @MainActor
    func testStaleServerURLReportIsIgnored() {
        let currentURL = URL(string: "https://new.tailnet.ts.net")!
        let oldURL = URL(string: "https://old.tailnet.ts.net")!
        let (store, _, watcher) = makeStore(serverURL: { currentURL })

        store.reportUnreachable(forServerURL: oldURL)

        XCTAssertEqual(store.state, .reachable)
        XCTAssertFalse(store.showsBanner)
        XCTAssertFalse(watcher.isRunning)
    }

    @MainActor
    func testStaleFailureStartedBeforeRecoveryIsIgnored() {
        let url = URL(string: "https://immich.tailnet.ts.net")!
        let (store, _, watcher) = makeStore(serverURL: { url })

        // Simulate a request that started while offline.
        let staleRequestStartedAt = ContinuousClock.now
        store.reportUnreachable(forServerURL: url, startedAt: staleRequestStartedAt)
        XCTAssertTrue(store.showsBanner)

        // Server recovers at a later instant.
        store.reportReachable(triggerRecovery: false)
        XCTAssertEqual(store.state, .reachable)
        XCTAssertFalse(watcher.isRunning)

        // The earlier in-flight request now times out — must not re-raise the banner.
        store.reportUnreachable(forServerURL: url, startedAt: staleRequestStartedAt)
        XCTAssertEqual(store.state, .reachable)
        XCTAssertFalse(store.showsBanner)
        XCTAssertFalse(watcher.isRunning)

        // A genuinely new request started after recovery failing DOES raise the banner.
        store.reportUnreachable(forServerURL: url, startedAt: .now)
        XCTAssertEqual(store.state, .unreachable)
        XCTAssertTrue(store.showsBanner)
    }

    @MainActor
    func testDismissStaysHiddenDuringOutageAndResetsOnForegroundOrRecovery() {
        let url = URL(string: "https://immich.tailnet.ts.net")!
        let (store, _, _) = makeStore(serverURL: { url })

        store.reportUnreachable(forServerURL: url)
        XCTAssertTrue(store.showsBanner)

        store.dismiss()
        XCTAssertFalse(store.showsBanner)
        XCTAssertEqual(store.state, .unreachable)

        // Repeated failures from scrolling uncached tiles must not re-pop a dismissed banner.
        store.reportUnreachable(forServerURL: url)
        XCTAssertFalse(store.showsBanner)

        // Foregrounding or pull-to-refresh resets dismissal so a still-offline server is noticed.
        store.resetDismissal()
        XCTAssertTrue(store.showsBanner)

        // Recovering increments recoveryGeneration and clears dismissal for any future outage.
        store.dismiss()
        store.reportReachable(triggerRecovery: false)
        XCTAssertEqual(store.state, .reachable)
        XCTAssertEqual(store.recoveryGeneration, 1)
        XCTAssertFalse(store.isDismissed)

        store.reportUnreachable(forServerURL: url)
        XCTAssertTrue(store.showsBanner)
    }

    @MainActor
    func testPassiveNetworkSuccessTriggersRecoveryCallback() async {
        let url = URL(string: "https://immich.tailnet.ts.net")!
        let (store, _, watcher) = makeStore(serverURL: { url })
        let recovered = expectation(description: "passive recovery triggers onRecovered")

        store.configure(onRecovered: { recovered.fulfill() })
        store.reportUnreachable(forServerURL: url)
        XCTAssertTrue(store.showsBanner)

        // Simulates a remote thumbnail succeeding off-main after Tailscale reconnects.
        store.recordNetworkSuccess()

        await fulfillment(of: [recovered], timeout: 2)
        XCTAssertEqual(store.state, .reachable)
        XCTAssertFalse(store.showsBanner)
        XCTAssertFalse(watcher.isRunning)
        XCTAssertEqual(store.recoveryGeneration, 1)
    }

    @MainActor
    func testRetrySuccessRecoversAndFiresCallback() async {
        let url = URL(string: "https://immich.tailnet.ts.net")!
        let (store, _, watcher) = makeStore(serverURL: { url })
        let recovered = expectation(description: "onRecovered called")

        store.configure(
            probe: { probedURL in
                XCTAssertEqual(probedURL, url)
                return true
            },
            onRecovered: { recovered.fulfill() }
        )

        store.reportUnreachable(forServerURL: url)
        XCTAssertTrue(store.showsBanner)

        store.retry()
        XCTAssertEqual(store.state, .checking)

        await fulfillment(of: [recovered], timeout: 2)
        XCTAssertEqual(store.state, .reachable)
        XCTAssertFalse(store.showsBanner)
        XCTAssertFalse(watcher.isRunning)
        XCTAssertEqual(store.recoveryGeneration, 1)
    }

    @MainActor
    func testRetryFailureReturnsToUnreachable() async {
        let url = URL(string: "https://immich.tailnet.ts.net")!
        let (store, _, watcher) = makeStore(serverURL: { url })
        var recoveredCount = 0

        store.configure(
            probe: { _ in false },
            onRecovered: { recoveredCount += 1 }
        )

        store.reportUnreachable(forServerURL: url)
        store.retry()
        XCTAssertEqual(store.state, .checking)

        let (returnedToUnreachable, token) = expectState(.unreachable, on: store, afterFirst: true)
        defer { token.cancel() }
        await fulfillment(of: [returnedToUnreachable], timeout: 2)

        XCTAssertEqual(store.state, .unreachable)
        XCTAssertTrue(store.showsBanner)
        XCTAssertTrue(watcher.isRunning)
        XCTAssertEqual(recoveredCount, 0)
        XCTAssertEqual(store.recoveryGeneration, 0)
    }

    private final class AtomicCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int {
            lock.withLock {
                value += 1
                return value
            }
        }
    }

    @MainActor
    func testUserRetryUpgradesInFlightAutoProbe() async {
        let url = URL(string: "https://immich.tailnet.ts.net")!
        let (store, _, watcher) = makeStore(serverURL: { url })
        let firstProbeStarted = expectation(description: "auto probe started")
        let recovered = expectation(description: "user retry succeeded")
        let counter = AtomicCounter()

        store.configure(
            probe: { _ in
                if counter.next() == 1 {
                    firstProbeStarted.fulfill()
                    // Hang until cancelled by the user tapping Retry.
                    try? await Task.sleep(for: .seconds(5))
                    return false
                }
                return true
            },
            onRecovered: { recovered.fulfill() }
        )

        store.reportUnreachable(forServerURL: url)
        watcher.simulatePathChange()
        await fulfillment(of: [firstProbeStarted], timeout: 2)

        // Even while the background auto-probe is running, tapping Retry shows `.checking`
        // immediately and takes over.
        store.retry()
        XCTAssertEqual(store.state, .checking)

        await fulfillment(of: [recovered], timeout: 2)
        XCTAssertEqual(store.state, .reachable)
    }

    @MainActor
    func testNetworkPathChangeAutoRecoversEvenWhenDismissed() async {
        let url = URL(string: "https://immich.tailnet.ts.net")!
        let (store, _, watcher) = makeStore(serverURL: { url })
        let recovered = expectation(description: "auto-recovered after path change")

        store.configure(
            probe: { _ in true },
            onRecovered: { recovered.fulfill() }
        )

        store.reportUnreachable(forServerURL: url)
        store.dismiss()
        XCTAssertFalse(store.showsBanner)
        XCTAssertTrue(watcher.isRunning)

        // Simulates Tailscale bringing up its VPN interface while Wi-Fi stayed connected.
        watcher.simulatePathChange()

        await fulfillment(of: [recovered], timeout: 2)
        XCTAssertEqual(store.state, .reachable)
        XCTAssertFalse(watcher.isRunning)
        XCTAssertEqual(store.recoveryGeneration, 1)
    }

    @MainActor
    func testFailedAutoProbeRetriesWithBoundedBackoffWithoutResettingWatcher() async {
        let url = URL(string: "https://immich.tailnet.ts.net")!
        let (store, _, watcher) = makeStore(serverURL: { url }, autoRetryBackoff: [.zero, .zero])
        let recovered = expectation(description: "recovered on backoff retry after VPN route settled")
        let attempts = AtomicCounter()

        store.configure(
            probe: { _ in
                // First probe runs before Tailscale's tunnel routes settle; second succeeds.
                attempts.next() >= 2
            },
            onRecovered: { recovered.fulfill() }
        )

        store.reportUnreachable(forServerURL: url)
        XCTAssertEqual(watcher.startCount, 1)

        watcher.simulatePathChange()
        await fulfillment(of: [recovered], timeout: 2)

        XCTAssertEqual(watcher.startCount, 1, "Failed auto-probe must not restart the path watcher")
        XCTAssertEqual(store.state, .reachable)
        XCTAssertFalse(watcher.isRunning)
    }

    @MainActor
    func testShowsBannerSkipsEligibilityChecksWhileReachable() {
        var eligibilityChecks = 0
        let (store, _, _) = makeStore(configured: {
            eligibilityChecks += 1
            return true
        })

        XCTAssertFalse(store.showsBanner)
        XCTAssertEqual(eligibilityChecks, 0)
    }

    @MainActor
    func testSessionChangeClearsBannerAndStopsWatcher() async {
        let url = URL(string: "https://immich.tailnet.ts.net")!
        let (store, session, watcher) = makeStore(serverURL: { url })

        store.reportUnreachable(forServerURL: url)
        XCTAssertTrue(store.showsBanner)
        XCTAssertTrue(watcher.isRunning)

        let (cleared, token) = expectState(.reachable, on: store, afterFirst: true)
        defer { token.cancel() }

        NotificationCenter.default.post(name: ImmichAuthSession.stateDidChangeNotification, object: session)
        await fulfillment(of: [cleared], timeout: 2)

        XCTAssertEqual(store.state, .reachable)
        XCTAssertFalse(store.showsBanner)
        XCTAssertFalse(watcher.isRunning)
    }

    // MARK: - Error classification

    func testUnreachableErrorClassification() {
        XCTAssertTrue(ImmichReachabilityStore.isUnreachableError(ImmichError.unreachable))
        XCTAssertTrue(ImmichReachabilityStore.isUnreachableError(URLError(.cannotFindHost)))
        XCTAssertTrue(ImmichReachabilityStore.isUnreachableError(URLError(.cannotConnectToHost)))
        XCTAssertTrue(ImmichReachabilityStore.isUnreachableError(URLError(.timedOut)))
        XCTAssertTrue(ImmichReachabilityStore.isUnreachableError(URLError(.dnsLookupFailed)))
        XCTAssertTrue(ImmichReachabilityStore.isUnreachableError(URLError(.notConnectedToInternet)))

        XCTAssertFalse(ImmichReachabilityStore.isUnreachableError(ImmichError.unauthorized))
        XCTAssertFalse(ImmichReachabilityStore.isUnreachableError(ImmichError.http(status: 500)))
        XCTAssertFalse(ImmichReachabilityStore.isUnreachableError(ImmichError.notConfigured))
        XCTAssertFalse(ImmichReachabilityStore.isUnreachableError(CancellationError()))
        XCTAssertFalse(ImmichReachabilityStore.isUnreachableError(URLError(.cancelled)))
    }

    // MARK: - Banner view

    @MainActor
    func testBannerSubtitleFormatting() {
        XCTAssertEqual(
            ImmichUnreachableBanner.subtitle(isPartnerLibrary: false, backupWaitingCount: 0),
            "Showing local & cached photos"
        )
        XCTAssertEqual(
            ImmichUnreachableBanner.subtitle(isPartnerLibrary: true, backupWaitingCount: 0),
            "Showing cached photos"
        )
        XCTAssertEqual(
            ImmichUnreachableBanner.subtitle(isPartnerLibrary: false, backupWaitingCount: 1),
            "1 item waiting to back up"
        )
        XCTAssertEqual(
            ImmichUnreachableBanner.subtitle(isPartnerLibrary: false, backupWaitingCount: 12),
            "12 items waiting to back up"
        )
        // Partner library never shows the user's own backup queue count.
        XCTAssertEqual(
            ImmichUnreachableBanner.subtitle(isPartnerLibrary: true, backupWaitingCount: 12),
            "Showing cached photos"
        )
    }

    @MainActor
    func testBannerLayoutAndActions() {
        let banner = ImmichUnreachableBanner()
        XCTAssertFalse(banner.insetsLayoutMarginsFromSafeArea,
                       "Banner sits inside the top safe area and must not inherit window safe-area insets into layoutMargins")
        var retries = 0
        var dismissals = 0
        banner.onRetry = { retries += 1 }
        banner.onDismiss = { dismissals += 1 }

        banner.configure(
            host: "immich.tailnet.ts.net",
            subtitle: ImmichUnreachableBanner.subtitle(isPartnerLibrary: false, backupWaitingCount: 0),
            isChecking: false
        )

        let size = banner.systemLayoutSizeFitting(
            CGSize(width: 375, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        XCTAssertGreaterThanOrEqual(size.height, 44)
        XCTAssertLessThanOrEqual(size.height, 72)

        banner.frame = CGRect(origin: .zero, size: size)
        banner.layoutIfNeeded()

        // Verify the subtitle fits completely without truncation at 375pt iPhone width.
        let subtitleLabel = findView(in: banner, identifier: "immichBanner.subtitle") as? UILabel
        XCTAssertNotNil(subtitleLabel)
        if let subtitleLabel {
            let intrinsicWidth = subtitleLabel.intrinsicContentSize.width
            XCTAssertLessThanOrEqual(intrinsicWidth, subtitleLabel.bounds.width + 1,
                                     "Subtitle should not truncate at 375pt width")
        }

        let retryButton = findView(in: banner, identifier: "immichBanner.retryButton") as? UIButton
        let dismissButton = findView(in: banner, identifier: "immichBanner.dismissButton") as? UIButton
        XCTAssertNotNil(retryButton)
        XCTAssertNotNil(dismissButton)
        XCTAssertEqual(retryButton?.isEnabled, true)

        retryButton?.sendActions(for: .touchUpInside)
        dismissButton?.sendActions(for: .touchUpInside)
        XCTAssertEqual(retries, 1)
        XCTAssertEqual(dismissals, 1)

        // Checking state disables Retry while keeping Dismiss available.
        banner.configure(host: "immich.tailnet.ts.net", subtitle: "Showing local & cached photos", isChecking: true)
        XCTAssertEqual(retryButton?.isEnabled, false)
        XCTAssertEqual(dismissButton?.isEnabled, true)
    }

    private func findView(in root: UIView, identifier: String) -> UIView? {
        if root.accessibilityIdentifier == identifier { return root }
        for subview in root.subviews {
            if let found = findView(in: subview, identifier: identifier) { return found }
        }
        return nil
    }
}
