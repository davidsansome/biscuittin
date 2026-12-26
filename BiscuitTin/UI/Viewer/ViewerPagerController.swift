import UIKit
import AVFoundation
import SwiftUI

/// Full-screen viewer (requirements 5–9).
///
/// A horizontally-paging collection view rather than `UIPageViewController`: it reuses pages,
/// keeps memory flat over a long swipe run, and gives direct control over the paging offset
/// during the dismissal drag.
final class ViewerPagerController: UIViewController {

    // MARK: - Dependencies

    /// Whose photos these are. The user's own can be rotated and deleted; a partner's (§22)
    /// belong to someone else, so the viewer only looks, shares, makes copies and shows info.
    enum Library {
        case own
        case partner
    }

    private let env: AppEnvironment
    private let library: Library
    private let metadataService: MetadataService
    private let videoProvider: VideoPlaybackProvider

    // MARK: - State

    private var items: [AssetStub]
    /// Ids that rotating a server-only photo has retired, and what each became.
    private var replacedIDs: [AssetID: AssetID] = [:]
    private(set) var currentIndex: Int
    private var isChromeVisible = true
    private var isDeleting = false
    private var isAudioSessionActive = false

    // MARK: - Views

    private let backdropView = UIView()
    private let contentContainer = UIView()
    private var collectionView: UICollectionView!
    private let toolbar = ViewerToolbar()
    private let expiredBanner = UIButton(type: .system)
    private let liveBadge = UIButton(type: .system)
    /// Active while the expired-session banner is showing, which would otherwise overlap it.
    private lazy var liveBadgeBelowBanner = liveBadge.topAnchor.constraint(
        equalTo: expiredBanner.bottomAnchor, constant: 8)

    private let transitionDelegate = ViewerTransitionDelegate()
    private weak var transitionSource: ViewerTransitionSource?

    /// Distance the dismissal drag must travel before releasing commits to it.
    private let dismissThreshold: CGFloat = 110

    private let infoPan = UIPanGestureRecognizer()
    private var infoDismissTap: UITapGestureRecognizer?
    private var infoModel: InfoViewModel?
    /// The info panel, from the moment it starts to appear until it has fully gone.
    private var infoPanel: InfoPanelController?
    private var infoLayout: InfoPanelLayout?
    private var infoProgress: CGFloat = 0
    private var infoDragStart: CGFloat = 0
    private var isInfoOpen = false
    /// Identifies the latest settle, so one that a new drag interrupted does not finish it.
    private var infoSettleID = 0

    init(env: AppEnvironment,
         items: [AssetStub],
         startIndex: Int,
         source: ViewerTransitionSource?,
         library: Library = .own) {
        self.env = env
        self.library = library
        self.metadataService = MetadataService(resolver: env.assetResolver)
        self.videoProvider = VideoPlaybackProvider(resolver: env.assetResolver,
                                                    session: env.immichSession)
        self.items = items
        self.currentIndex = max(0, min(startIndex, max(0, items.count - 1)))
        self.transitionSource = source
        super.init(nibName: nil, bundle: nil)

        modalPresentationStyle = .overFullScreen
        modalPresentationCapturesStatusBarAppearance = true
        transitionDelegate.source = source
        transitionDelegate.destination = self
        transitionDelegate.viewerFrameProvider = { [weak self] in self?.currentTransitionGeometry() }
        transitioningDelegate = transitionDelegate
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var prefersStatusBarHidden: Bool { !isChromeVisible }
    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        backdropView.backgroundColor = .black
        backdropView.frame = view.bounds
        backdropView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(backdropView)

        contentContainer.frame = view.bounds
        contentContainer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(contentContainer)

        configureCollectionView()
        configureToolbar()
        configureExpiredBanner()
        configureLiveBadge()
        configureDismissGesture()
        configureInfoGesture()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if let layout = collectionView.collectionViewLayout as? UICollectionViewFlowLayout,
           layout.itemSize != collectionView.bounds.size,
           collectionView.bounds.size != .zero {
            layout.itemSize = collectionView.bounds.size
            layout.invalidateLayout()
            // Keep the current page pinned across a bounds change (rotation).
            collectionView.setContentOffset(
                CGPoint(x: CGFloat(currentIndex) * collectionView.bounds.width, y: 0),
                animated: false)
        }
        env.imageLoader.updateScreenMetrics(scale: view.window?.screen.scale ?? traitCollection.displayScale,
                                            size: view.bounds.size)
        updateVideoControlInsets()
    }

    /// Keeps video transport controls clear of the toolbar. Must run at layout time: safe-area
    /// insets are still zero when cells are first configured, which would let the scrubber
    /// collide with the toolbar buttons.
    private func updateVideoControlInsets() {
        let inset = currentVideoControlInset
        for case let cell as ViewerPageCell in collectionView.visibleCells {
            cell.videoView.bottomInset = inset
        }
    }

    private var currentVideoControlInset: CGFloat {
        ViewerToolbar.contentHeight + view.safeAreaInsets.bottom + 8
    }

    /// The panel's layout is worked out for one screen size, so a resize closes it.
    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        removeInfoPanel()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        activateCurrentPage()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isBeingDismissed {
            currentCell()?.videoView.detachPlayer()
            deactivateAudioSessionIfNeeded()
        } else {
            currentCell()?.videoView.pause()
        }
        currentCell()?.stopMotion()
    }

    // MARK: - Setup

    private func configureCollectionView() {
        let layout = UICollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.minimumLineSpacing = 0
        layout.minimumInteritemSpacing = 0
        layout.sectionInset = .zero

        collectionView = UICollectionView(frame: contentContainer.bounds, collectionViewLayout: layout)
        collectionView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        collectionView.backgroundColor = .clear
        collectionView.isPagingEnabled = true
        collectionView.showsHorizontalScrollIndicator = false
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(ViewerPageCell.self, forCellWithReuseIdentifier: ViewerPageCell.reuseIdentifier)
        contentContainer.addSubview(collectionView)

        // Jump to the tapped asset before the first frame so no intermediate page is shown.
        collectionView.performBatchUpdates(nil) { [weak self] _ in
            guard let self, self.currentIndex > 0 else { return }
            self.collectionView.scrollToItem(at: IndexPath(item: self.currentIndex, section: 0),
                                             at: .centeredHorizontally, animated: false)
        }
    }

    private func configureToolbar() {
        toolbar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(toolbar)
        NSLayoutConstraint.activate([
            toolbar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            toolbar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            toolbar.heightAnchor.constraint(equalToConstant: ViewerToolbar.contentHeight + 90)
        ])

        toolbar.onBack = { [weak self] in self?.dismissViewer() }
        toolbar.onLiveText = { [weak self] in self?.toggleLiveTextHighlight() }
        toolbar.onInfo = { [weak self] in self?.showInfo() }
        toolbar.onRotateLeft = { [weak self] in self?.rotateCurrent(clockwise: false) }
        toolbar.onRotateRight = { [weak self] in self?.rotateCurrent(clockwise: true) }
        toolbar.onEdit = { [weak self] in self?.editCurrent() }
        toolbar.onDelete = { [weak self] in self?.deleteCurrent() }
        toolbar.onShare = { [weak self] in self?.shareCurrent() }
        toolbar.setEditingAvailable(library == .own)
    }

    private func configureDismissGesture() {
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleDismissPan(_:)))
        pan.delegate = self
        contentContainer.addGestureRecognizer(pan)
    }

    /// On the root view rather than `contentContainer`, because a swipe up from the bottom of
    /// the screen often starts on a toolbar button, and the toolbar is not in that container.
    private func configureInfoGesture() {
        infoPan.addTarget(self, action: #selector(handleInfoPan(_:)))
        infoPan.delegate = self
        view.addGestureRecognizer(infoPan)

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTapOutsideInfo(_:)))
        tap.delegate = self
        view.addGestureRecognizer(tap)
        infoDismissTap = tap
    }

    // MARK: - Live Photos (§23)

    /// Marks a Live Photo, and plays it on a tap: press-and-hold is not discoverable, nor
    /// something VoiceOver can do.
    private func configureLiveBadge() {
        var config = UIButton.Configuration.plain()
        config.image = UIImage(systemName: "livephoto",
                               withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold))
        config.imagePadding = 4
        config.attributedTitle = AttributedString("LIVE", attributes: AttributeContainer([
            .font: UIFont.systemFont(ofSize: 12, weight: .semibold)]))
        config.baseForegroundColor = .white
        config.background.backgroundColor = UIColor.black.withAlphaComponent(0.45)
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 8, bottom: 6, trailing: 10)
        liveBadge.configuration = config
        liveBadge.accessibilityLabel = "Play Live Photo"
        liveBadge.isHidden = true
        liveBadge.translatesAutoresizingMaskIntoConstraints = false
        liveBadge.addAction(UIAction { [weak self] _ in self?.currentCell()?.toggleMotion() }, for: .touchUpInside)
        view.addSubview(liveBadge)
        let top = liveBadge.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8)
        // Lower than the banner's resistance to being squashed, or it would give way instead.
        top.priority = .defaultLow
        NSLayoutConstraint.activate([
            liveBadge.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 12),
            top
        ])
        liveBadgeBelowBanner.isActive = !expiredBanner.isHidden
    }

    private func motion(for stub: AssetStub) async throws -> LivePhotoMotion {
        guard let asset = await asset(for: stub) else { throw VideoPlaybackProvider.PlaybackError.requestFailed }
        let scale = view.window?.screen.scale ?? traitCollection.displayScale
        let size = CGSize(width: view.bounds.width * scale, height: view.bounds.height * scale)
        let motion = try await videoProvider.motion(for: asset, targetSize: size) { [env] in
            try await env.remoteLibrary.livePhotoVideoID(for: $0)
        }
        videoProvider.prepareAudioSessionForMotion()
        return motion
    }

    // MARK: - Expired session

    /// Remote photos that are not already cached cannot load while the session is expired, and
    /// fall back to their grid thumbnail. This says why, instead of leaving a soft page
    /// unexplained.
    private func configureExpiredBanner() {
        var config = UIButton.Configuration.filled()
        config.cornerStyle = .capsule
        config.baseBackgroundColor = .systemOrange
        config.baseForegroundColor = .white
        config.image = UIImage(systemName: "exclamationmark.icloud",
                               withConfiguration: UIImage.SymbolConfiguration(pointSize: 14,
                                                                              weight: .semibold))
        config.imagePadding = 6
        config.title = "Immich session expired · Sign In"
        expiredBanner.configuration = config
        expiredBanner.accessibilityLabel = "Immich session expired. Sign in again."
        expiredBanner.translatesAutoresizingMaskIntoConstraints = false
        expiredBanner.addAction(UIAction { [weak self] _ in self?.presentSettings() },
                                for: .touchUpInside)
        view.addSubview(expiredBanner)
        NSLayoutConstraint.activate([
            expiredBanner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            expiredBanner.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor,
                                               constant: 8)
        ])

        NotificationCenter.default.addObserver(self,
                                               selector: #selector(sessionStateDidChange),
                                               name: ImmichAuthSession.stateDidChangeNotification,
                                               object: env.immichSession)
        expiredBanner.isHidden = env.immichSession.state != .expired
    }

    @objc private func sessionStateDidChange() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let wasExpired = !self.expiredBanner.isHidden
            let state = self.env.immichSession.state
            self.expiredBanner.isHidden = state != .expired
            self.liveBadgeBelowBanner.isActive = !self.expiredBanner.isHidden
            // Pages that fell back to a thumbnail while expired would otherwise keep it until
            // they were paged away from and back.
            if wasExpired, case .signedIn = state {
                self.collectionView.reloadItems(at: self.collectionView.indexPathsForVisibleItems)
                self.collectionView.layoutIfNeeded()
                self.activateCurrentPage()
            }
        }
    }

    private func presentSettings() {
        let host = UIHostingController(rootView: SettingsScreen(viewModel: env.makeSettingsViewModel()))
        present(host, animated: true)
    }

    // MARK: - Chrome (requirement 7)

    private func setChromeAlpha(_ alpha: CGFloat) {
        toolbar.alpha = alpha
        expiredBanner.alpha = alpha
        liveBadge.alpha = alpha
    }

    private func toggleChrome() {
        setChromeVisible(!isChromeVisible, animated: true)
    }

    private func setChromeVisible(_ visible: Bool, animated: Bool) {
        guard visible != isChromeVisible else { return }
        isChromeVisible = visible

        let apply = {
            self.setChromeAlpha(visible ? 1 : 0)
            self.setNeedsStatusBarAppearanceUpdate()
        }
        animated ? UIView.animate(withDuration: 0.22, animations: apply) : apply()
        currentCell()?.setChromeVisible(visible, animated: animated)
    }

    // MARK: - Paging

    private func cell(at index: Int) -> ViewerPageCell? {
        collectionView.cellForItem(at: IndexPath(item: index, section: 0)) as? ViewerPageCell
    }

    private func currentCell() -> ViewerPageCell? {
        cell(at: currentIndex)
    }

    private func updateCurrentIndexFromScroll() {
        guard collectionView.bounds.width > 0 else { return }
        let page = Int((collectionView.contentOffset.x / collectionView.bounds.width).rounded())
        let clamped = max(0, min(page, items.count - 1))
        guard clamped != currentIndex else { return }

        // Leaving a video page: stop playback and release the player immediately.
        if let leaving = cell(at: currentIndex) {
            leaving.videoView.detachPlayer()
            leaving.resetZoom(animated: false)
            leaving.setCurrentPage(false)
        }
        currentIndex = clamped
        if items.indices.contains(currentIndex), items[currentIndex].kind != .video {
            deactivateAudioSessionIfNeeded()
        }
        activateCurrentPage()
    }

    /// Starts video playback for the page that just became current (§13.2).
    private func activateCurrentPage() {
        guard items.indices.contains(currentIndex) else { return }
        let stub = items[currentIndex]
        toolbar.setRotationAvailable(env.photoActions.canRotate(stub.kind))
        toolbar.setEditAvailable(stub.kind != .video)
        liveBadge.isHidden = stub.kind != .livePhoto
        currentCell()?.setChromeVisible(isChromeVisible, animated: false)
        currentCell()?.setCurrentPage(true)
        updateLiveTextState()
        prepareInfo(for: stub)

        guard stub.kind == .video, let cell = currentCell() else { return }
        cell.videoView.showLoading()

        let task = Task { [weak self, weak cell] in
            guard let self else { return }
            guard let asset = await self.asset(for: stub) else {
                await MainActor.run {
                    guard let cell, cell.stub?.id == stub.id else { return }
                    cell.videoView.showError("This video isn’t available.")
                    self.deactivateAudioSessionIfNeeded()
                }
                return
            }
            do {
                let item = try await self.videoProvider.playerItem(for: asset)
                try Task.checkCancellation()
                await MainActor.run {
                    guard let cell, cell.stub?.id == stub.id else { return }
                    self.videoProvider.activateAudioSessionForPlayback()
                    self.isAudioSessionActive = true
                    cell.videoView.attach(player: AVPlayer(playerItem: item), autoplay: true)
                    cell.setChromeVisible(self.isChromeVisible && self.infoPanel == nil, animated: false)
                }
            } catch is CancellationError {
                return
            } catch {
                await MainActor.run {
                    guard let cell, cell.stub?.id == stub.id else { return }
                    cell.videoView.showError("This video isn’t available.")
                    self.deactivateAudioSessionIfNeeded()
                }
            }
        }
        cell.videoView.setLoadTask(task)
    }

    private func deactivateAudioSessionIfNeeded() {
        guard isAudioSessionActive else { return }
        isAudioSessionActive = false
        DispatchQueue.global(qos: .utility).async {
            do {
                try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            } catch {
                Log.ui.error("Audio session deactivation failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    // MARK: - Live Text (D25)

    private func toggleLiveTextHighlight() {
        guard let cell = currentCell(), cell.liveTextHasText else { return }
        cell.isLiveTextHighlighted.toggle()
        updateLiveTextState()
    }

    private func updateLiveTextState() {
        let cell = currentCell()
        toolbar.setLiveText(available: cell?.liveTextHasText ?? false,
                            highlighted: cell?.isLiveTextHighlighted ?? false)
        // A drag that starts on a selection handle belongs to the selection, not the pager.
        collectionView.isScrollEnabled = !(cell?.hasActiveTextSelection ?? false)
    }

    // MARK: - Dismissal (requirement 6)

    private func dismissViewer() {
        currentCell()?.videoView.detachPlayer()
        deactivateAudioSessionIfNeeded()
        dismiss(animated: true)
    }

    @objc private func handleDismissPan(_ gesture: UIPanGestureRecognizer) {
        let translation = gesture.translation(in: view)
        let velocity = gesture.velocity(in: view)

        switch gesture.state {
        case .changed:
            let progress = min(1, max(0, translation.y / (view.bounds.height * 0.6)))
            let scale = 1 - progress * 0.25
            contentContainer.transform = CGAffineTransform(translationX: translation.x * 0.6,
                                                           y: translation.y)
                .scaledBy(x: scale, y: scale)
            backdropView.alpha = 1 - progress * 0.9
            setChromeAlpha(isChromeVisible ? max(0, 1 - progress * 3) : 0)

        case .ended, .cancelled:
            let shouldDismiss = gesture.state == .ended
                && (translation.y > dismissThreshold || velocity.y > 900)
            if shouldDismiss {
                dismissViewer()
            } else {
                UIView.animate(withDuration: 0.28,
                               delay: 0,
                               usingSpringWithDamping: 0.85,
                               initialSpringVelocity: 0.4,
                               options: [.curveEaseOut]) {
                    self.contentContainer.transform = .identity
                    self.backdropView.alpha = 1
                    self.setChromeAlpha(self.isChromeVisible ? 1 : 0)
                }
            }
        default:
            break
        }
    }

    // MARK: - Rotate and delete (requirement 10)

    /// Optimistic: the on-screen image turns immediately and the real edit runs behind it,
    /// reverting with a toast on failure (§14 P4). No `await` precedes the visible effect.
    private func rotateCurrent(clockwise: Bool) {
        guard library == .own, items.indices.contains(currentIndex) else { return }
        let stub = items[currentIndex]
        guard env.photoActions.canRotate(stub.kind) else {
            Toast.show("This item can’t be rotated yet.", in: view)
            return
        }
        guard let cell = currentCell() else {
            Log.device("ui", "rotateCurrent aborted: no cell for index \(currentIndex)")
            return
        }

        cell.previewRotation(clockwise: clockwise)

        Task { [weak self] in
            guard let self else { return }
            let outcome = await self.env.photoActions.rotate(ids: [stub.id], clockwise: clockwise)

            for failure in outcome.failures {
                Log.device("ui", "rotate failed for \(failure.id.raw): \(failure.error)")
            }
            for skipped in outcome.skippedUnsupported {
                Log.device("ui", "rotate skipped \(skipped.raw): no rotator for its media kind")
            }

            // A server-only failure still rotated the photo on this device, so the preview must
            // stand; reverting it showed the old orientation for an edit that had landed.
            guard !outcome.succeeded.isEmpty || !outcome.partiallySucceeded.isEmpty else {
                if let targetIndex = self.itemIndex(of: stub.id) {
                    self.cell(at: targetIndex)?.revertPreviewRotation()
                }
                let message = Toast.message(for: outcome, verb: "rotated")
                    ?? outcome.firstError?.userMessage
                    ?? "Rotation failed."
                Toast.show(message, in: self.view)
                return
            }
            if let message = Toast.message(for: outcome, verb: "rotated") {
                Toast.show(message, in: self.view)
            }
            // The real rendition has different dimensions; reload the page so it re-fits.
            await self.adoptReplacement(of: stub.id)
            if let targetIndex = self.itemIndex(of: stub.id) {
                self.reloadPageAfterEdit(at: targetIndex)
            }
        }
    }

    /// A server-only photo has a new id once rotated. Without taking it on, the page would load
    /// the old picture and the next action would find nothing.
    private func adoptReplacement(of id: AssetID) async {
        guard id.localIdentifier == nil, let index = itemIndex(of: id) else { return }
        let old = items[index].id
        guard let current = await env.timelineStore.fullyResolvedAsset(for: old)?.stub else { return }
        guard let index = items.firstIndex(where: { $0.id == old }) else {
            // Another rotation got here first, and this one's result may be newer.
            return await adoptReplacement(of: id)
        }
        guard current.id != old else { return }
        // Every entry points at the newest id, and none at itself: turning a photo back can
        // return it to an id it had before.
        for (key, value) in replacedIDs where value == old { replacedIDs[key] = current.id }
        replacedIDs[old] = current.id
        replacedIDs[current.id] = nil
        items[index] = current
    }

    /// Where a photo is now, including under an id it had before being rotated here.
    private func itemIndex(of id: AssetID) -> Int? {
        let current = replacedIDs[id] ?? id
        return items.firstIndex { $0.id == current }
    }

    private func deleteCurrent() {
        guard library == .own, !isDeleting, items.indices.contains(currentIndex) else { return }
        isDeleting = true
        let stub = items[currentIndex]

        Task { [weak self] in
            guard let self else { return }
            defer { self.isDeleting = false }
            let plan = await self.env.photoActions.deletePlan(ids: [stub.id])
            if plan.needsInAppConfirmation {
                guard await self.confirmDelete(plan: plan) else { return }
            }
            let outcome = await self.env.photoActions.delete(ids: [stub.id])
            guard !outcome.succeeded.isEmpty else {
                if let error = outcome.firstError {
                    Toast.show(error.userMessage, in: self.view)
                }
                return
            }
            self.advanceAfterDeleting(stub.id)
        }
    }

    // MARK: - Edit (§13.5)

    private func editCurrent() {
        guard items.indices.contains(currentIndex), presentedViewController == nil else { return }
        let stub = items[currentIndex]
        guard stub.kind != .video else { return }
        let editor = PhotoEditorController(stub: stub,
                                           placeholder: currentCell()?.displayedImageView?.image,
                                           canEdit: library == .own,
                                           env: env,
                                           loadAsset: { [weak self] in await self?.asset(for: stub) },
                                           onSave: { [weak self] in await self?.editSaved($0) })
        present(PhotoEditorController.presentable(editor), animated: true)
    }

    private func shareCurrent() {
        guard items.indices.contains(currentIndex) else { return }
        let stub = items[currentIndex]

        Task { [weak self] in
            guard let self else { return }
            let shared: (items: [Any], failures: [(id: AssetID, error: Error)])
            switch self.library {
            case .own:
                shared = await self.env.shareService.activityItems(for: [stub.id])
            case .partner:
                let assets = await self.asset(for: stub).map { [$0] } ?? []
                shared = await self.env.shareService.activityItems(for: assets)
            }
            let (items, failures) = shared
            guard !items.isEmpty else {
                let message = failures.first?.error.userMessage
                    ?? "Couldn’t share this item."
                Toast.show(message, in: self.view)
                return
            }
            self.presentActivity(items: items, anchor: self.toolbar.shareButton)
        }
    }

    /// Anchors the iPad popover on the button that opened it; a nil `sourceView` crashes on
    /// iPad the first time the share sheet is presented from a regular (non-compact) size class.
    private func presentActivity(items: [Any], anchor: UIView) {
        let activityVC = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let popover = activityVC.popoverPresentationController {
            popover.sourceView = anchor
            popover.sourceRect = anchor.bounds
        }
        present(activityVC, animated: true)
    }

    /// Confirms deletions that reach the server (D11). Purely local deletions rely on the
    /// system's own confirmation and never reach here.
    private func confirmDelete(plan: DeletePlan) async -> Bool {
        guard presentedViewController == nil else { return false }
        return await withCheckedContinuation { continuation in
            let count = plan.total
            let noun = count == 1 ? "item" : "\(count) items"
            let alert = UIAlertController(
                title: "Delete \(noun)?",
                message: "This deletes from this \(DeviceName.current) and moves the copy on Immich to its trash.",
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { _ in
                continuation.resume(returning: false)
            })
            alert.addAction(UIAlertAction(title: "Delete", style: .destructive) { _ in
                continuation.resume(returning: true)
            })
            present(alert, animated: true)
        }
    }

    /// Computes the next `currentIndex` after removing an item at `removed`, or `nil` when empty.
    static func indexAfterRemoving(_ removed: Int, currentIndex: Int, remainingCount: Int) -> Int? {
        guard remainingCount > 0 else { return nil }
        if removed < currentIndex {
            return currentIndex - 1
        }
        if removed == currentIndex {
            return min(removed, remainingCount - 1)
        }
        return currentIndex
    }

    /// Moves to the next asset after a delete, or leaves if that was the last one.
    private func advanceAfterDeleting(_ id: AssetID) {
        guard let removed = itemIndex(of: id) else { return }
        items.remove(at: removed)

        guard let nextIndex = Self.indexAfterRemoving(removed,
                                                      currentIndex: currentIndex,
                                                      remainingCount: items.count) else {
            deactivateAudioSessionIfNeeded()
            dismiss(animated: true)
            return
        }
        currentIndex = nextIndex
        collectionView.reloadData()
        collectionView.layoutIfNeeded()
        collectionView.setContentOffset(
            CGPoint(x: CGFloat(currentIndex) * collectionView.bounds.width, y: 0), animated: false)
        activateCurrentPage()
    }

    /// Shows a saved edit, then brings the server's copy up to date in the background.
    private func editSaved(_ session: EditSession) async {
        guard !session.savesAsNewPhoto else {
            Toast.show("Saved as a new photo", in: view)
            return
        }
        let id = session.asset.id
        await env.photoActions.refreshAfterEdit(id)
        if let index = items.firstIndex(where: { $0.id == id }) { reloadPageAfterEdit(at: index) }
        Task { [weak self, env] in
            do {
                try await env.photoActions.pushEdit(of: session.asset)
            } catch {
                Log.device("ui", "edited photo not pushed to the server: \(error)")
                guard let self else { return }
                Toast.show("Saved on this \(DeviceName.current), but the copy on Immich couldn’t be updated yet.",
                           in: self.view)
            }
        }
    }

    private func reloadPageAfterEdit(at index: Int) {
        guard items.indices.contains(index) else { return }
        let indexPath = IndexPath(item: index, section: 0)
        collectionView.reloadItems(at: [indexPath])
        collectionView.layoutIfNeeded()
        if index == currentIndex {
            activateCurrentPage()
        }
    }

    // MARK: - Info panel (requirement 9)

    /// Starts reading the page's details now, so they are there before the panel is.
    private func prepareInfo(for stub: AssetStub) {
        let model = InfoViewModel(stub: stub,
                                  resolveAsset: { [weak self] in await self?.asset(for: stub) },
                                  metadataService: metadataService)
        model.prefetch()
        infoModel = model
        // The page was reloaded under an open panel, for example when a rotation finished.
        if infoPanel != nil {
            let wasOpen = isInfoOpen
            removeInfoPanel()
            if wasOpen, installInfoPanel() {
                setInfoProgress(1)
                finishInfoSettle(open: true)
            }
        }
    }

    private func showInfo() {
        guard infoPanel == nil, installInfoPanel() else { return }
        settleInfo(open: true, velocity: 0)
    }

    /// Adds the panel in its closed position, off the bottom of the screen.
    private func installInfoPanel() -> Bool {
        guard let infoModel, let cell = currentCell(),
              presentedViewController == nil, !isBeingPresented, !isBeingDismissed else { return false }

        let layout = InfoPanelLayout(bounds: view.bounds.size, imageFrame: cell.contentFrame)
        let panel = InfoPanelController(viewModel: infoModel,
                                        bottomInset: view.safeAreaInsets.bottom,
                                        onDone: { [weak self] in self?.settleInfo(open: false, velocity: 0) })
        addChild(panel)
        panel.view.frame = CGRect(x: 0, y: layout.openTop, width: view.bounds.width,
                                  height: layout.travel + InfoPanelController.overhang)
        view.addSubview(panel.view)
        panel.didMove(toParent: self)
        panel.view.layoutIfNeeded()

        infoPanel = panel
        infoLayout = layout
        infoModel.load()
        infoModel.holdsUpdates = true
        // Paging, zooming and playback controls are off until the panel has gone.
        contentContainer.isUserInteractionEnabled = false
        cell.setChromeVisible(false, animated: true)
        setInfoProgress(0)
        return true
    }

    private func removeInfoPanel() {
        guard let panel = infoPanel else { return }
        infoSettleID += 1
        [panel.view, contentContainer, toolbar, expiredBanner, liveBadge].forEach { $0.layer.removeAllAnimations() }
        setInfoProgress(0)
        panel.willMove(toParent: nil)
        panel.view.removeFromSuperview()
        panel.removeFromParent()
        infoPanel = nil
        infoLayout = nil
        isInfoOpen = false
        infoModel?.holdsUpdates = false
        contentContainer.isUserInteractionEnabled = true
        currentCell()?.setChromeVisible(isChromeVisible, animated: true)
    }

    private func setInfoProgress(_ progress: CGFloat) {
        guard let infoPanel, let infoLayout else { return }
        infoProgress = progress
        infoPanel.view.transform = CGAffineTransform(translationX: 0, y: infoLayout.panelOffset(at: progress))
        contentContainer.transform = infoLayout.imageTransform(at: progress)
        setChromeAlpha(isChromeVisible ? max(0, 1 - progress * 3) : 0)
    }

    @objc private func handleInfoPan(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            if infoPanel == nil {
                guard installInfoPanel() else { return }
            } else {
                catchInfoPanel()
            }
            infoDragStart = infoProgress
            // Drop the distance it takes to recognise a drag, so the panel does not jump by it.
            // Only that much: when the main thread is busy the first event can arrive with most
            // of a quick swipe already behind it, and that movement has to count.
            let moved = gesture.translation(in: view).y
            let slop = min(abs(moved), 10)
            gesture.setTranslation(CGPoint(x: 0, y: moved < 0 ? moved + slop : moved - slop), in: view)
            followInfoDrag(gesture)
        case .changed:
            followInfoDrag(gesture)
        case .ended, .cancelled, .failed:
            guard let infoLayout else { return }
            followInfoDrag(gesture)
            let velocity = gesture.state == .ended ? -gesture.velocity(in: view).y / infoLayout.travel : 0
            settleInfo(open: InfoPanelLayout.settlesOpen(progress: infoProgress,
                                                         velocity: velocity,
                                                         startedOpen: isInfoOpen),
                       velocity: velocity)
        default:
            break
        }
    }

    private func followInfoDrag(_ gesture: UIPanGestureRecognizer) {
        guard let infoLayout else { return }
        let moved = -gesture.translation(in: view).y / infoLayout.travel
        setInfoProgress(min(1, max(0, infoDragStart + moved)))
    }

    /// Stops a settle in flight and takes over from wherever it had visibly got to.
    private func catchInfoPanel() {
        guard let infoPanel, let infoLayout else { return }
        infoSettleID += 1
        infoModel?.holdsUpdates = true
        let offset = infoPanel.view.layer.presentation()?.affineTransform().ty
            ?? infoPanel.view.transform.ty
        [infoPanel.view, contentContainer, toolbar, expiredBanner, liveBadge].forEach { $0.layer.removeAllAnimations() }
        setInfoProgress(infoLayout.progress(forPanelOffset: offset))
    }

    /// Animates to fully open or closed. `velocity` is in progress per second, and carries the
    /// finger's speed into the animation.
    private func settleInfo(open: Bool, velocity: CGFloat) {
        guard infoPanel != nil else { return }
        infoModel?.holdsUpdates = true
        infoSettleID += 1
        let id = infoSettleID
        let remaining = (open ? 1 : 0) - infoProgress
        // UIKit's spring velocity is relative to the distance left to travel.
        let springVelocity = abs(remaining) > 0.01 ? min(20, max(0, velocity / remaining)) : 0
        UIView.animate(withDuration: 0.4, delay: 0,
                       usingSpringWithDamping: 1, initialSpringVelocity: springVelocity,
                       options: [.allowUserInteraction]) {
            self.setInfoProgress(open ? 1 : 0)
        } completion: { _ in
            guard id == self.infoSettleID else { return }
            self.finishInfoSettle(open: open)
        }
    }

    private func finishInfoSettle(open: Bool) {
        guard open else { return removeInfoPanel() }
        isInfoOpen = true
        infoModel?.holdsUpdates = false
        UIAccessibility.post(notification: .screenChanged, argument: infoPanel?.view)
    }

    @objc private func handleTapOutsideInfo(_ gesture: UITapGestureRecognizer) {
        settleInfo(open: false, velocity: 0)
    }

    /// The full asset behind a page. A partner's asset is not in the timeline, but it never has
    /// a local copy, so the stub alone describes it.
    private func asset(for stub: AssetStub) async -> Asset? {
        switch library {
        case .own:
            if let asset = await env.timelineStore.asset(for: stub.id) { return asset }
            // Just rotated, and not in the index yet.
            return await env.timelineStore.fullyResolvedAsset(for: stub.id)
        case .partner:
            guard let immichID = stub.id.immichID else { return nil }
            return Asset(id: stub.id, facets: [.remote(immichID: immichID)], stub: stub)
        }
    }

    // MARK: - Transition geometry

    private func currentTransitionGeometry() -> (frame: CGRect, image: UIImage?, id: AssetID)? {
        guard items.indices.contains(currentIndex) else { return nil }
        let stub = items[currentIndex]

        guard let cell = currentCell() else {
            return (view.bounds, nil, stub.id)
        }

        if stub.kind == .video {
            // Videos fly to/from the poster frame's aspect-fit rect.
            let frame = cell.videoView.convert(cell.videoView.bounds, to: nil)
            return (frame, nil, stub.id)
        }

        guard let imageView = cell.displayedImageView, let image = imageView.image else {
            return (view.bounds, nil, stub.id)
        }
        let frame = imageView.superview?.convert(imageView.frame, to: nil)
            ?? imageView.convert(imageView.bounds, to: nil)
        return (frame, image, stub.id)
    }
}

// MARK: - Data source

extension ViewerPagerController: UICollectionViewDataSource {
    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        items.count
    }

    func collectionView(_ collectionView: UICollectionView,
                        cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: ViewerPageCell.reuseIdentifier,
                                                      for: indexPath)
        guard let page = cell as? ViewerPageCell, items.indices.contains(indexPath.item) else { return cell }

        page.configure(stub: items[indexPath.item],
                       loader: env.imageLoader,
                       toolbarInset: currentVideoControlInset)
        page.onSingleTap = { [weak self] in self?.toggleChrome() }
        let stub = items[indexPath.item]
        page.loadMotion = { [weak self] in
            guard let self else { throw CancellationError() }
            return try await self.motion(for: stub)
        }
        page.onMotionError = { [weak self] _ in
            guard let self else { return }
            Toast.show("This Live Photo couldn’t be played.", in: self.view)
        }
        page.onLiveTextChange = { [weak self, weak page] in
            guard let self, let page, page === self.currentCell() else { return }
            self.updateLiveTextState()
        }
        // Covers a page (re)created while already current, e.g. after a rotate reloads it.
        page.setCurrentPage(indexPath.item == currentIndex)
        page.setChromeVisible(isChromeVisible, animated: false)
        return page
    }
}

// MARK: - Delegate

extension ViewerPagerController: UICollectionViewDelegateFlowLayout {
    func collectionView(_ collectionView: UICollectionView,
                        layout collectionViewLayout: UICollectionViewLayout,
                        sizeForItemAt indexPath: IndexPath) -> CGSize {
        collectionView.bounds.size
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        updateCurrentIndexFromScroll()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        updateCurrentIndexFromScroll()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { updateCurrentIndexFromScroll() }
    }
}

// MARK: - Gesture arbitration

extension ViewerPagerController: UIGestureRecognizerDelegate {
    enum VerticalDrag {
        case up, down
    }

    /// Nil when the drag is not clearly vertical, which leaves it to horizontal paging.
    static func verticalDrag(for velocity: CGPoint) -> VerticalDrag? {
        guard abs(velocity.y) > abs(velocity.x) else { return nil }
        return velocity.y > 0 ? .down : .up
    }

    /// The dismissal (down) and info (up) drags only take over when the gesture is clearly
    /// vertical and the page is not zoomed in — otherwise horizontal paging and
    /// pan-while-zoomed keep priority (§13.2).
    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === infoDismissTap {
            guard let panel = infoPanel?.view else { return false }
            return !panel.bounds.contains(gestureRecognizer.location(in: panel))
        }
        guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
        if let infoPanel {
            return pan === infoPan && infoPanShouldBegin(over: infoPanel)
        }
        guard currentCell()?.isAtMinimumZoom ?? true else { return false }
        // Dragging a selection handle would otherwise dismiss the viewer or open the info panel.
        if let cell = currentCell(), cell.hasActiveTextSelection || cell.isLiveTextHighlighted {
            return false
        }
        return Self.verticalDrag(for: pan.velocity(in: view)) == (pan === infoPan ? .up : .down)
    }

    /// Over the panel's list, a drag scrolls. The exception is pulling down when it is already at
    /// the top, which moves the panel, as on a system sheet.
    private func infoPanShouldBegin(over panel: InfoPanelController) -> Bool {
        guard let direction = Self.verticalDrag(for: infoPan.velocity(in: view)) else { return false }
        guard let scroll = panel.scrollView(at: infoPan.location(in: panel.view)) else { return true }
        return direction == .down && scroll.contentOffset.y <= -scroll.adjustedContentInset.top + 0.5
    }

    /// Makes the list wait for the decision above instead of racing it.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldBeRequiredToFailBy other: UIGestureRecognizer) -> Bool {
        guard gestureRecognizer === infoPan, let panel = infoPanel?.view,
              other is UIPanGestureRecognizer, let otherView = other.view else { return false }
        return otherView.isDescendant(of: panel)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        false
    }
}

// MARK: - ViewerTransitionDestination

extension ViewerPagerController: ViewerTransitionDestination {
    var transitionBackdropView: UIView { backdropView }

    /// The paged photo and the chrome sitting over it. Both stay hidden until the zoom lands,
    /// so the viewer reads as black while the tile flies in rather than showing the photo at
    /// full size the instant it is presented.
    var transitionRevealViews: [UIView] {
        [contentContainer, toolbar] + [expiredBanner, liveBadge].filter { !$0.isHidden }
    }
}
