import Photos
import SwiftUI
import UIKit

/// The Edit screen (§13.5): the photo, with the current tab's controls below it, or beside it
/// when the screen is wider than it is tall.
///
/// Crop and Adjust save to the photo with Done. Resize has Share and Save Copy in that place, so
/// there is no way to save over the original from there. An edit carries over from tab to tab,
/// whether or not it has been saved.
final class PhotoEditorController: UIViewController {
    enum Tab: Int, CaseIterable {
        case crop, adjust, resize

        var title: String {
            switch self {
            case .crop: "Crop"
            case .adjust: "Adjust"
            case .resize: "Resize"
            }
        }

        var symbol: String {
            switch self {
            case .crop: "crop.rotate"
            case .adjust: "dial.min"
            case .resize: "arrow.down.right.and.arrow.up.left"
            }
        }
    }

    private let edit: EditModel
    private let resize: ResizeModel
    private let canEdit: Bool
    private let loadAsset: () async -> Asset?
    private let onSave: (EditSession) async -> Void

    private var currentTab: Tab
    private let photoView = ZoomablePhotoView()
    private let cropView = CropView()
    private let caption = CaptionPill()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let tabBar = UITabBar()
    private var panels: [Tab: UIViewController] = [:]
    private var panelHeights: [Tab: CGFloat] = [:]

    private var loadTask: Task<Void, Never>?
    private var observers: [Task<Void, Never>] = []
    private var previewLoop: Task<Void, Never>?
    private var previewsRequested = 0
    /// The crop `photoView` is showing. Its zoom only makes sense while this stays the same.
    private var shownGeometry: EditRecipe?
    private var isComparing = false
    private var isWorking = false
    private var hintedTabs = Set<Tab>()

    private lazy var cancelItem = UIBarButtonItem(systemItem: canEdit ? .cancel : .close,
                                                  primaryAction: UIAction { [weak self] _ in self?.cancel() })
    private lazy var resetItem = UIBarButtonItem(primaryAction: UIAction(title: "Reset") {
        [weak self] _ in self?.reset()
    })
    private lazy var doneItem = UIBarButtonItem(primaryAction: UIAction(title: "Done") {
        [weak self] _ in self?.done()
    })
    private lazy var saveCopyItem = UIBarButtonItem(primaryAction: UIAction(title: "Save Copy") {
        [weak self] _ in self?.saveCopy()
    })
    private lazy var shareItem = UIBarButtonItem(title: "Share", image: UIImage(systemName: "square.and.arrow.up"),
                                                 primaryAction: UIAction { [weak self] _ in self?.share() })
    private let savingItem: UIBarButtonItem = {
        let indicator = UIActivityIndicatorView(style: .medium)
        indicator.startAnimating()
        indicator.accessibilityLabel = "Saving"
        return UIBarButtonItem(customView: indicator)
    }()

    /// - Parameters:
    ///   - placeholder: whatever the viewer is showing, so the photo is there at once.
    ///   - canEdit: false for photos that can only be copied, which leaves just Resize.
    ///   - onSave: runs after Done has saved, before the screen closes.
    init(stub: AssetStub, placeholder: UIImage?, canEdit: Bool, env: AppEnvironment,
         loadAsset: @escaping () async -> Asset?, onSave: @escaping (EditSession) async -> Void) {
        self.canEdit = canEdit
        self.loadAsset = loadAsset
        self.onSave = onSave
        currentTab = canEdit ? .crop : .resize
        edit = EditModel(stub: stub, edits: env.photoEdits, isReadOnly: !canEdit)
        resize = ResizeModel(stub: stub, copies: env.photoCopies, appSettings: env.settings)
        super.init(nibName: nil, bundle: nil)
        photoView.setImage(placeholder, resetZoom: true)
        cropView.setImage(placeholder)
        cropView.show(EditRecipe(), sourceSize: placeholder?.size ?? edit.sourceSize, animated: false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        loadTask?.cancel()
        observers.forEach { $0.cancel() }
    }

    /// Wraps the editor in the navigation bar that carries its actions.
    static func presentable(_ editor: PhotoEditorController) -> UIViewController {
        let navigation = UINavigationController(rootViewController: editor)
        navigation.overrideUserInterfaceStyle = .dark
        navigation.modalPresentationStyle = .fullScreen
        navigation.modalTransitionStyle = .crossDissolve
        return navigation
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        if !canEdit { title = Tab.resize.title }
        navigationItem.leftBarButtonItem = cancelItem
        doneItem.style = .prominent
        saveCopyItem.style = .prominent
        shareItem.accessibilityLabel = "Share copy"

        photoView.isAccessibilityElement = true
        photoView.accessibilityTraits = .image
        view.addSubview(photoView)
        let hold = UILongPressGestureRecognizer(target: self, action: #selector(handleHold(_:)))
        hold.minimumPressDuration = 0.2
        photoView.addGestureRecognizer(hold)

        cropView.isUserInteractionEnabled = false
        cropView.lockedRatio = { [weak edit] in edit?.lockedRatio }
        cropView.onCropChange = { [weak edit] in edit?.setCrop($0) }
        view.addSubview(cropView)

        addPanels()
        if canEdit { addTabBar() }
        caption.alpha = 0
        view.addSubview(caption)
        view.addSubview(spinner)

        edit.onGeometryChange = { [weak self] animated in self?.showCrop(animated: animated) }
        edit.onAdjustmentsChange = { [weak self] in self?.requestPreview() }

        showTab(animated: false)
        updateActions()
        observe()
        load()
    }

    private func addPanels() {
        func add(_ panel: UIHostingController<some View>, for tab: Tab) {
            // Panels are placed clear of the safe area here, so SwiftUI must not inset them again.
            panel.safeAreaRegions = []
            panel.view.backgroundColor = .clear
            addChild(panel)
            view.addSubview(panel.view)
            panel.didMove(toParent: self)
            panels[tab] = panel
        }
        func heightHandler(_ tab: Tab) -> (CGFloat) -> Void {
            { [weak self] height in
                guard let self, height != self.panelHeights[tab] else { return }
                self.panelHeights[tab] = height
                self.view.setNeedsLayout()
            }
        }
        if canEdit {
            add(UIHostingController(rootView: CropPanel(
                model: edit, onContentHeight: heightHandler(.crop),
                onStraightening: { [weak self] in self?.cropView.setGridVisible($0) })), for: .crop)
            add(UIHostingController(rootView: AdjustPanel(
                model: edit, onContentHeight: heightHandler(.adjust))), for: .adjust)
        }
        add(UIHostingController(rootView: ResizePanel(
            model: resize, onContentHeight: heightHandler(.resize),
            onEnterSize: { [weak self] in self?.enterSize() },
            onEnterLimit: { [weak self] in self?.enterLimit() })), for: .resize)
    }

    private func addTabBar() {
        tabBar.items = Tab.allCases.map {
            UITabBarItem(title: $0.title, image: UIImage(systemName: $0.symbol), tag: $0.rawValue)
        }
        tabBar.selectedItem = tabBar.items?[currentTab.rawValue]
        tabBar.delegate = self
        tabBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(tabBar)
        NSLayoutConstraint.activate([
            tabBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tabBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tabBar.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    private func load() {
        loadTask = Task { [weak self, edit, loadAsset] in
            await edit.load(loadAsset)
            guard let self, !Task.isCancelled else { return }
            self.spinner.stopAnimating()
            if let message = edit.errorMessage {
                self.resize.fail(message)
                if self.currentTab != .resize { self.showCaption(message) }
                self.updateActions()
                return
            }
            await self.renderPicture()
            self.cropView.isUserInteractionEnabled = true
            self.showCrop(animated: false)
            self.startResizing()
            self.updateActions()
            if self.canEdit, edit.session?.savesAsNewPhoto == true, self.currentTab != .resize {
                self.hintedTabs.insert(self.currentTab)
                self.showCaption("Changes are saved as a new photo")
                self.hideCaption(after: 4)
            }
        }
        // Only for a photo that has to be downloaded first; others open too fast for it.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(0.6))
            guard let self, !self.edit.isLoaded, self.edit.errorMessage == nil, self.currentTab != .resize else { return }
            self.spinner.startAnimating()
        }
    }

    private func observe() {
        observers.append(Task { [weak self, edit] in
            for await _ in edit.$recipe.values { self?.updateActions() }
        })
        observers.append(Task { [weak self, resize] in
            for await copy in resize.$copy.values {
                guard let self else { return }
                self.updateActions()
                guard let copy, self.currentTab == .resize, !self.isComparing else { continue }
                self.photoView.setImage(copy.preview, resetZoom: false)
            }
        })
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        showHint()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        var area = view.bounds.inset(by: view.safeAreaInsets)
        if canEdit { area.size.height = max(0, tabBar.frame.minY - area.minY) }
        let isWide = area.width > area.height
        let width = min(360, area.width * 0.45)
        for (tab, panel) in panels {
            // On small phones or with large text the controls scroll, so the photo keeps a
            // usable share.
            let height = min(panelHeights[tab] ?? 0, area.height * 0.6)
            panel.view.frame = isWide
                ? CGRect(x: area.maxX - width, y: area.minY, width: width, height: area.height)
                : CGRect(x: area.minX, y: area.maxY - height, width: area.width, height: height)
        }
        let panel = panels[currentTab]?.view.frame ?? .zero
        let picture = isWide
            ? CGRect(x: area.minX, y: area.minY, width: area.width - width, height: area.height)
            : CGRect(x: area.minX, y: area.minY, width: area.width, height: area.height - panel.height)
        photoView.frame = picture
        cropView.frame = picture
        cropView.layoutIfNeeded()
        spinner.center = CGPoint(x: picture.midX, y: picture.midY)
        layoutCaption()
    }

    // MARK: - Tabs

    private func select(_ tab: Tab) {
        guard tab != self.currentTab else { return }
        self.currentTab = tab
        hideCaption(after: 0)
        updateActions()
        startResizing()
        Task {
            // The next picture has to be ready before it is shown, or the previous state of the
            // photo flashes up.
            await renderPicture()
            guard self.currentTab == tab else { return }
            showTab(animated: true)
            showHint()
            if tab == .adjust, await edit.sharpenPreview() { requestPreview() }
        }
        showPanel(animated: true)
    }

    private func showTab(animated: Bool) {
        let isCropping = currentTab == .crop
        UIView.animate(withDuration: animated ? 0.2 : 0) {
            self.cropView.alpha = isCropping ? 1 : 0
            self.photoView.alpha = isCropping ? 0 : 1
        }
        photoView.accessibilityLabel = currentTab == .resize ? "Preview of the copy" : "Photo"
        if !animated { showPanel(animated: false) }
    }

    private func showPanel(animated: Bool) {
        view.setNeedsLayout()
        UIView.animate(withDuration: animated ? 0.2 : 0) {
            for (tab, panel) in self.panels { panel.view.alpha = tab == self.currentTab ? 1 : 0 }
            self.view.layoutIfNeeded()
        }
        for (tab, panel) in panels { panel.view.accessibilityElementsHidden = tab != self.currentTab }
    }

    private func startResizing() {
        guard currentTab == .resize, let session = edit.session, let renderer = edit.copyRenderer else { return }
        resize.show(edit.recipe, source: session.source, renderer: renderer)
    }

    // MARK: - Picture

    private func showCrop(animated: Bool) {
        cropView.show(edit.recipe, sourceSize: edit.sourceSize, animated: animated)
    }

    /// Renders one at a time and always finishes with the newest values, so the photo follows
    /// the ruler as fast as the device can manage.
    private func requestPreview() {
        previewsRequested += 1
        guard previewLoop == nil else { return }
        previewLoop = Task { [weak self] in
            var finished = -1
            while let self, finished != self.previewsRequested {
                finished = self.previewsRequested
                await self.renderPicture()
            }
            self?.previewLoop = nil
        }
    }

    private func renderPicture() async {
        guard let preview = edit.preview else { return }
        let recipe = edit.recipe
        if currentTab == .crop {
            guard let image = try? await preview.uncropped(recipe) else { return }
            cropView.setImage(image)
            return
        }
        var geometry = recipe
        geometry.adjustments = ColorAdjustments()
        // Resize shows the copy itself once there is one.
        if currentTab == .resize, resize.copy != nil, geometry == shownGeometry { return }
        guard let image = try? await preview.edited(recipe), !isComparing, currentTab != .crop else { return }
        photoView.setImage(image, resetZoom: geometry != shownGeometry)
        shownGeometry = geometry
    }

    // MARK: - Comparing

    @objc private func handleHold(_ gesture: UILongPressGestureRecognizer) {
        switch gesture.state {
        case .began:
            isComparing = true
            showBefore()
        case .ended, .cancelled, .failed:
            isComparing = false
            hideCaption(after: 0)
            if currentTab == .resize, let copy = resize.copy {
                photoView.setImage(copy.preview, resetZoom: false)
            } else {
                requestPreview()
            }
        default:
            break
        }
    }

    /// Shows the photo without what this tab does to it.
    private func showBefore() {
        let tab = currentTab
        Task { [weak self] in
            guard let self else { return }
            let image = tab == .resize ? await self.resize.uncompressedPreview()
                                       : try? await self.edit.preview?.unadjusted(self.edit.recipe)
            // The finger may have lifted while it was being made.
            guard self.isComparing, let image else { return }
            self.photoView.setImage(image, resetZoom: false)
            self.showCaption(tab == .adjust ? "Without adjustments"
                             : self.resize.isEdited ? "Full size" : "Original")
        }
    }

    private func showHint() {
        guard currentTab != .crop, edit.errorMessage == nil, hintedTabs.insert(currentTab).inserted else { return }
        showCaption("Hold to compare")
        hideCaption(after: 2.5)
    }

    private func showCaption(_ text: String) {
        caption.layer.removeAllAnimations()
        caption.text = text
        layoutCaption()
        caption.alpha = 1
    }

    private func hideCaption(after delay: TimeInterval) {
        UIView.animate(withDuration: 0.25, delay: delay) { self.caption.alpha = 0 }
    }

    private func layoutCaption() {
        let size = caption.intrinsicContentSize
        caption.frame = CGRect(x: photoView.frame.midX - size.width / 2,
                               y: photoView.frame.maxY - size.height - 12,
                               width: size.width, height: size.height)
    }

    // MARK: - Typed values

    private func enterSize() {
        askForNumbers(title: "Size in pixels",
                      message: "Fill in either one. With both, the copy fits inside them. "
                          + "Copies are never larger than the original.",
                      placeholders: ["Width", "Height"],
                      keyboard: .numberPad) { [resize] in resize.setSize(width: $0[0], height: $0[1]) }
    }

    private func enterLimit() {
        askForNumbers(title: "Size limit in MB", message: nil, placeholders: ["2"],
                      keyboard: .decimalPad) { [resize] in resize.setLimit(megabytes: $0[0]) }
    }

    /// UIKit rather than SwiftUI's `.alert`, which ignores this screen's dark style and draws
    /// white text on a light dialog.
    private func askForNumbers(title: String, message: String?, placeholders: [String],
                               keyboard: UIKeyboardType, onSet: @escaping ([String]) -> Void) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.overrideUserInterfaceStyle = .dark
        for placeholder in placeholders {
            alert.addTextField {
                $0.placeholder = placeholder
                $0.accessibilityLabel = placeholders.count > 1 ? placeholder : title
                $0.keyboardType = keyboard
                $0.keyboardAppearance = .dark
            }
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
        let set = UIAlertAction(title: "Set", style: .default) { [weak alert] _ in
            onSet((alert?.textFields ?? []).map { $0.text ?? "" })
        }
        alert.addAction(set)
        alert.preferredAction = set
        present(alert, animated: true)
    }

    // MARK: - Actions

    private func updateActions() {
        let items: [UIBarButtonItem]
        switch currentTab {
        case .crop, .adjust:
            items = [isWorking ? savingItem : doneItem, .fixedSpace(8), resetItem]
            doneItem.isEnabled = edit.errorMessage == nil
            resetItem.isEnabled = !isWorking && (currentTab == .crop ? edit.recipe.changesGeometry
                                                              : !edit.recipe.adjustments.isIdentity)
        case .resize:
            items = [saveCopyItem, shareItem]
            let isReady = resize.copy != nil && !isWorking
            saveCopyItem.isEnabled = isReady
            shareItem.isEnabled = isReady
        }
        if navigationItem.rightBarButtonItems?.map(ObjectIdentifier.init) != items.map(ObjectIdentifier.init) {
            navigationItem.rightBarButtonItems = items
        }
    }

    private func reset() {
        if currentTab == .crop { edit.resetGeometry() } else { edit.resetAdjustments() }
    }

    private func cancel() {
        guard !isWorking else { return }
        guard edit.hasChanges else {
            dismiss(animated: true)
            return
        }
        let sheet = UIAlertController(title: nil, message: nil, preferredStyle: .actionSheet)
        sheet.overrideUserInterfaceStyle = .dark
        sheet.addAction(UIAlertAction(title: "Discard Changes", style: .destructive) { [weak self] _ in
            self?.dismiss(animated: true)
        })
        sheet.addAction(UIAlertAction(title: "Keep Editing", style: .cancel))
        sheet.popoverPresentationController?.barButtonItem = cancelItem
        present(sheet, animated: true)
    }

    private func done() {
        guard edit.hasChanges, let session = edit.session else {
            dismiss(animated: true)
            return
        }
        view.isUserInteractionEnabled = false
        perform {
            defer { self.view.isUserInteractionEnabled = true }
            do {
                try await self.edit.save()
            } catch let error as PHPhotosError where error.code == .userCancelled {
                return   // Declined in the system's own dialog; the edit is still here.
            }
            await self.onSave(session)
            self.dismiss(animated: true)
        }
    }

    private func share() {
        perform {
            let url = try await self.resize.fileForSharing()
            let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
            activity.overrideUserInterfaceStyle = .dark
            activity.popoverPresentationController?.barButtonItem = self.shareItem
            self.present(activity, animated: true)
        }
    }

    private func saveCopy() {
        perform {
            try await self.resize.saveCopy()
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            Toast.show("Copy saved to your library", in: self.view)
        }
    }

    /// Runs one action at a time, so a double tap cannot save two copies.
    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !isWorking else { return }
        isWorking = true
        updateActions()
        Task {
            do {
                try await action()
            } catch {
                Log.device("ui", "edit screen action failed: \(error)")
                Toast.show(error.userMessage, in: self.view)
            }
            self.isWorking = false
            self.updateActions()
        }
    }
}

extension PhotoEditorController: UITabBarDelegate {
    func tabBar(_ tabBar: UITabBar, didSelect item: UITabBarItem) {
        Tab(rawValue: item.tag).map(select)
    }
}

/// Small label over the bottom of the photo.
private final class CaptionPill: UILabel {
    override init(frame: CGRect) {
        super.init(frame: frame)
        font = .preferredFont(forTextStyle: .caption1)
        textColor = .white
        textAlignment = .center
        backgroundColor = UIColor.black.withAlphaComponent(0.6)
        clipsToBounds = true
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: CGSize {
        let size = super.intrinsicContentSize
        return CGSize(width: size.width + 24, height: size.height + 12)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        layer.cornerRadius = bounds.height / 2
    }
}
