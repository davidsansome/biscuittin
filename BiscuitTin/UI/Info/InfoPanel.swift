import SwiftUI
import UIKit

/// Where the info panel and the photo above it sit, for any point of the drag (§13.3).
///
/// `progress` runs from 0 (panel off the bottom of the screen) to 1 (photo at the very top, panel
/// directly below it). Everything is linear in it, so the panel's edge stays under the finger and
/// an animated settle passes through the same positions a drag does.
struct InfoPanelLayout: Equatable {
    /// Distance from the top of the screen to the panel's top edge once open.
    let openTop: CGFloat
    private let bounds: CGSize
    private let imageTop: CGFloat
    private let openScale: CGFloat

    /// Taller photos are scaled down to this share of the height; the panel needs the rest.
    private static let maximumImageShare: CGFloat = 0.5
    /// Very wide photos would otherwise put the panel's header under the status bar.
    private static let minimumImageShare: CGFloat = 0.25

    init(bounds: CGSize, imageFrame: CGRect) {
        self.bounds = bounds
        let limit = bounds.height * Self.maximumImageShare
        openScale = imageFrame.height > limit ? limit / imageFrame.height : 1
        openTop = max(imageFrame.height * openScale, bounds.height * Self.minimumImageShare)
        imageTop = imageFrame.minY
    }

    /// How far the panel, and so the finger, travels between closed and open.
    var travel: CGFloat { max(1, bounds.height - openTop) }

    /// Vertical shift of the panel from its open position.
    func panelOffset(at progress: CGFloat) -> CGFloat { travel * (1 - progress) }

    func progress(forPanelOffset offset: CGFloat) -> CGFloat {
        min(1, max(0, 1 - offset / travel))
    }

    /// Transform for the full-screen view containing the photo, which scales about its centre.
    func imageTransform(at progress: CGFloat) -> CGAffineTransform {
        let scale = 1 + (openScale - 1) * progress
        let centre = bounds.height / 2
        let top = imageTop * (1 - progress)
        return CGAffineTransform(a: scale, b: 0, c: 0, d: scale,
                                 tx: 0, ty: top - centre - scale * (imageTop - centre))
    }

    /// Whether letting go here should finish open. `velocity` is in progress per second. The
    /// threshold leans towards the direction the drag set out in.
    static func settlesOpen(progress: CGFloat, velocity: CGFloat, startedOpen: Bool) -> Bool {
        progress + velocity * 0.15 > (startedOpen ? 0.7 : 0.3)
    }
}

/// The panel itself: rounded card, grabber, and the SwiftUI content. The viewer positions it.
///
/// Not a system sheet, because UIKit offers no way to drive a sheet's presentation from a drag
/// that starts outside it.
final class InfoPanelController: UIViewController {
    /// Extra height below the screen's edge, so a settling spring cannot lift the card off it.
    static let overhang: CGFloat = 60

    private let host: UIHostingController<InfoSheet>

    init(viewModel: InfoViewModel, bottomInset: CGFloat, onDone: @escaping () -> Void) {
        host = UIHostingController(rootView: InfoSheet(viewModel: viewModel,
                                                       bottomInset: bottomInset + Self.overhang,
                                                       onDone: onDone))
        // The panel moves through the safe area as it is dragged. Tracking it would re-lay out the
        // content mid-drag, so the inset it needs at rest is passed in instead.
        host.safeAreaRegions = []
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemGroupedBackground
        view.layer.cornerRadius = 24
        view.layer.cornerCurve = .continuous
        view.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        view.clipsToBounds = true
        view.accessibilityViewIsModal = true

        addChild(host)
        host.view.backgroundColor = .clear
        host.view.frame = view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view)
        host.didMove(toParent: self)
    }

    override func accessibilityPerformEscape() -> Bool {
        host.rootView.onDone()
        return true
    }

    /// The list's scroll view, if `point` (in this view's coordinates) falls inside it.
    func scrollView(at point: CGPoint) -> UIScrollView? {
        func search(_ root: UIView) -> UIScrollView? {
            if let scroll = root as? UIScrollView { return scroll }
            return root.subviews.lazy.compactMap(search).first
        }
        guard let scroll = search(host.view),
              scroll.convert(scroll.bounds, to: view).contains(point) else { return nil }
        return scroll
    }
}
