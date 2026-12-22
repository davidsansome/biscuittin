import AVFoundation
import UIKit
import XCTest
@testable import BiscuitTin

@MainActor
final class ViewerUITests: XCTestCase {

    func testZoomablePhotoViewResetsZoomStateWhenImageCleared() {
        let view = ZoomablePhotoView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        view.layoutIfNeeded()

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 1000, height: 1000))
        let image = renderer.image { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 1000, height: 1000))
        }

        view.setImage(image, resetZoom: true)
        XCTAssertTrue(view.isAtMinimumZoom)

        view.setZoomScale(view.minimumZoomScale * 2, animated: false)
        XCTAssertFalse(view.isAtMinimumZoom)

        view.setImage(nil, resetZoom: true)
        XCTAssertTrue(view.isAtMinimumZoom)
        XCTAssertEqual(view.minimumZoomScale, 1, accuracy: 0.001)
        XCTAssertEqual(view.maximumZoomScale, 1, accuracy: 0.001)
        XCTAssertEqual(view.zoomScale, 1, accuracy: 0.001)
        XCTAssertEqual(view.contentSize, .zero)
        XCTAssertEqual(view.contentOffset, .zero)
        XCTAssertEqual(view.contentInset, .zero)
        XCTAssertEqual(view.imageView.frame, .zero)
    }

    func testVideoPlayerPageViewResetsErrorAndControlsOnDetach() {
        let view = VideoPlayerPageView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let controlsStack = view.subviews.compactMap { $0 as? UIStackView }.first
        let errorLabel = view.subviews.compactMap { $0 as? UILabel }.first
        let spinner = view.subviews.compactMap { $0 as? UIActivityIndicatorView }.first

        XCTAssertNotNil(controlsStack)
        XCTAssertNotNil(errorLabel)
        XCTAssertNotNil(spinner)

        view.showError("Unavailable")
        XCTAssertEqual(controlsStack?.isHidden, true)
        XCTAssertEqual(errorLabel?.isHidden, false)

        view.detachPlayer()
        XCTAssertEqual(controlsStack?.isHidden, false)
        XCTAssertEqual(errorLabel?.isHidden, true)
        XCTAssertEqual(spinner?.isAnimating, false)

        view.showError("Unavailable again")
        view.showLoading()
        XCTAssertEqual(errorLabel?.isHidden, true)
        XCTAssertEqual(spinner?.isAnimating, true)

        view.attach(player: AVPlayer(), autoplay: false)
        XCTAssertEqual(controlsStack?.isHidden, false)
        XCTAssertEqual(errorLabel?.isHidden, true)
        XCTAssertEqual(spinner?.isAnimating, false)
    }

    func testPlayPauseButtonHidesOnPlayAndReturnsOnTap() throws {
        let view = VideoPlayerPageView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let button = try XCTUnwrap(view.subviews.compactMap { $0 as? UIButton }.first)
        let controls = try XCTUnwrap(view.subviews.compactMap { $0 as? UIStackView }.first)
        var chromeVisible = true
        view.onSingleTap = {
            chromeVisible.toggle()
            view.setControlsVisible(chromeVisible, animated: false)
        }

        view.attach(player: AVPlayer(), autoplay: true)
        view.setControlsVisible(true, animated: false)
        XCTAssertEqual(button.alpha, 0)
        XCTAssertEqual(controls.alpha, 1)

        // The first tap only brings the button back; the next hides everything.
        view.handleSingleTap()
        XCTAssertEqual(button.alpha, 1)
        XCTAssertTrue(chromeVisible)
        view.handleSingleTap()
        XCTAssertEqual(button.alpha, 0)
        XCTAssertFalse(chromeVisible)

        // Playback that starts with the chrome hidden: one tap restores both.
        view.play()
        view.handleSingleTap()
        XCTAssertEqual(button.alpha, 1)
        XCTAssertTrue(chromeVisible)

        view.play()
        XCTAssertEqual(button.alpha, 0)
        view.detachPlayer()
        XCTAssertEqual(button.alpha, 0, "must not reappear while the viewer closes")
        view.prepareForReuse()
        XCTAssertEqual(button.alpha, 1)
    }

    func testIndexAfterRemovingHandlesAllPositions() {
        // Removed before current: shift current index back by 1 to stay on the same item.
        XCTAssertEqual(ViewerPagerController.indexAfterRemoving(1, currentIndex: 3, remainingCount: 4), 2)
        // Removed after current: current index is unaffected.
        XCTAssertEqual(ViewerPagerController.indexAfterRemoving(4, currentIndex: 2, remainingCount: 4), 2)
        // Removed current in the middle: stay at same slot (next item shifts in).
        XCTAssertEqual(ViewerPagerController.indexAfterRemoving(2, currentIndex: 2, remainingCount: 4), 2)
        // Removed current at the end: clamp to new last index.
        XCTAssertEqual(ViewerPagerController.indexAfterRemoving(3, currentIndex: 3, remainingCount: 3), 2)
        // Removed the last remaining item: returns nil so viewer dismisses.
        XCTAssertNil(ViewerPagerController.indexAfterRemoving(0, currentIndex: 0, remainingCount: 0))
    }

    func testVerticalDragDirection() {
        XCTAssertEqual(ViewerPagerController.verticalDrag(for: CGPoint(x: 50, y: -300)), .up)
        XCTAssertEqual(ViewerPagerController.verticalDrag(for: CGPoint(x: -50, y: 300)), .down)
        // Mostly horizontal, or exactly diagonal: paging keeps the gesture.
        XCTAssertNil(ViewerPagerController.verticalDrag(for: CGPoint(x: 300, y: -50)))
        XCTAssertNil(ViewerPagerController.verticalDrag(for: CGPoint(x: 300, y: -300)))
    }

    private func imageFrame(_ frame: CGRect, at progress: CGFloat, layout: InfoPanelLayout,
                            in bounds: CGSize) -> CGRect {
        let toCentre = CGAffineTransform(translationX: -bounds.width / 2, y: -bounds.height / 2)
        return frame.applying(toCentre
            .concatenating(layout.imageTransform(at: progress))
            .concatenating(toCentre.inverted()))
    }

    func testInfoPanelLayoutPutsPhotoAtTopWithPanelBelow() {
        let bounds = CGSize(width: 400, height: 800)
        let landscape = CGRect(x: 0, y: 250, width: 400, height: 300)
        let portrait = CGRect(x: 0, y: 0, width: 400, height: 800)
        for frame in [landscape, portrait] {
            let layout = InfoPanelLayout(bounds: bounds, imageFrame: frame)
            XCTAssertEqual(layout.imageTransform(at: 0), .identity)
            XCTAssertEqual(layout.openTop + layout.panelOffset(at: 0), bounds.height)

            let open = imageFrame(frame, at: 1, layout: layout, in: bounds)
            XCTAssertEqual(open.minY, 0, accuracy: 0.01)
            XCTAssertEqual(open.midX, bounds.width / 2, accuracy: 0.01)
            XCTAssertEqual(open.maxY, layout.openTop, accuracy: 0.01)

            // The panel never covers the photo on the way.
            for progress in stride(from: CGFloat(0), through: 1, by: 0.1) {
                XCTAssertLessThanOrEqual(
                    imageFrame(frame, at: progress, layout: layout, in: bounds).maxY,
                    layout.openTop + layout.panelOffset(at: progress) + 0.01)
            }
        }
    }

    func testInfoPanelProgressTracksPanelOffset() {
        let layout = InfoPanelLayout(bounds: CGSize(width: 400, height: 800),
                                     imageFrame: CGRect(x: 0, y: 250, width: 400, height: 300))
        XCTAssertEqual(layout.progress(forPanelOffset: layout.panelOffset(at: 0.4)), 0.4, accuracy: 0.001)
        XCTAssertEqual(layout.progress(forPanelOffset: 5000), 0)
        XCTAssertEqual(layout.progress(forPanelOffset: -10), 1)
    }

    func testInfoPanelSettling() {
        // A short slow drag falls back; a flick or a longer drag goes through.
        XCTAssertFalse(InfoPanelLayout.settlesOpen(progress: 0.1, velocity: 0, startedOpen: false))
        XCTAssertTrue(InfoPanelLayout.settlesOpen(progress: 0.1, velocity: 2, startedOpen: false))
        XCTAssertTrue(InfoPanelLayout.settlesOpen(progress: 0.4, velocity: 0, startedOpen: false))
        XCTAssertTrue(InfoPanelLayout.settlesOpen(progress: 0.9, velocity: 0, startedOpen: true))
        XCTAssertFalse(InfoPanelLayout.settlesOpen(progress: 0.9, velocity: -2, startedOpen: true))
        XCTAssertFalse(InfoPanelLayout.settlesOpen(progress: 0.5, velocity: 0, startedOpen: true))
    }

    func testDoubleTapTakesPriorityOverImageViewTapsButNotLongPress() {
        let view = ZoomablePhotoView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        view.layoutIfNeeded()

        let taps = (view.gestureRecognizers ?? []).compactMap { $0 as? UITapGestureRecognizer }
        let doubleTap = taps.first { $0.numberOfTapsRequired == 2 }
        let singleTap = taps.first { $0.numberOfTapsRequired == 1 }
        XCTAssertNotNil(doubleTap)
        XCTAssertNotNil(singleTap)
        guard let doubleTap, let singleTap,
              let doubleDelegate = doubleTap.delegate,
              let singleDelegate = singleTap.delegate else {
            return XCTFail("Expected tap gestures with delegates")
        }

        // Simulate Live Text overlay subview inside imageView.
        let overlay = UIView(frame: view.imageView.bounds)
        view.imageView.addSubview(overlay)

        let overlaySingleTap = UITapGestureRecognizer()
        overlaySingleTap.numberOfTapsRequired = 1
        overlay.addGestureRecognizer(overlaySingleTap)

        let overlayDoubleTap = UITapGestureRecognizer()
        overlayDoubleTap.numberOfTapsRequired = 2
        overlay.addGestureRecognizer(overlayDoubleTap)

        let overlayLongPress = UILongPressGestureRecognizer()
        overlay.addGestureRecognizer(overlayLongPress)

        let overlayPan = UIPanGestureRecognizer()
        overlay.addGestureRecognizer(overlayPan)

        let externalView = UIView()
        let externalTap = UITapGestureRecognizer()
        externalView.addGestureRecognizer(externalTap)

        // Both double-tap zoom and single-tap chrome toggle take priority over tap gestures
        // inside imageView (single-tap yields via gestureRecognizerShouldBegin when Live Text
        // owns the tap).
        XCTAssertEqual(doubleDelegate.gestureRecognizer?(doubleTap, shouldBeRequiredToFailBy: overlaySingleTap), true)
        XCTAssertEqual(doubleDelegate.gestureRecognizer?(doubleTap, shouldBeRequiredToFailBy: overlayDoubleTap), true)
        XCTAssertEqual(singleDelegate.gestureRecognizer?(singleTap, shouldBeRequiredToFailBy: overlaySingleTap), true)
        XCTAssertEqual(singleDelegate.gestureRecognizer?(singleTap, shouldBeRequiredToFailBy: overlayDoubleTap), true)

        // Long press (text selection) and pan (selection handles) must never be blocked.
        XCTAssertEqual(doubleDelegate.gestureRecognizer?(doubleTap, shouldBeRequiredToFailBy: overlayLongPress), false)
        XCTAssertEqual(singleDelegate.gestureRecognizer?(singleTap, shouldBeRequiredToFailBy: overlayLongPress), false)
        XCTAssertEqual(doubleDelegate.gestureRecognizer?(doubleTap, shouldBeRequiredToFailBy: overlayPan), false)
        XCTAssertEqual(singleDelegate.gestureRecognizer?(singleTap, shouldBeRequiredToFailBy: overlayPan), false)

        // Gestures outside imageView are unaffected.
        XCTAssertEqual(doubleDelegate.gestureRecognizer?(doubleTap, shouldBeRequiredToFailBy: externalTap), false)
        XCTAssertEqual(singleDelegate.gestureRecognizer?(singleTap, shouldBeRequiredToFailBy: externalTap), false)
    }

    func testDoubleTapArbitratesRealLiveTextGestureRecognizers() async throws {
        try XCTSkipUnless(LiveText.isSupported, "Live Text unsupported on this destination")

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        let view = ZoomablePhotoView(frame: window.bounds)
        window.addSubview(view)
        window.makeKeyAndVisible()

        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 800, height: 800))
        let image = renderer.image { ctx in
            UIColor.white.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 800, height: 800))
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.boldSystemFont(ofSize: 72),
                .foregroundColor: UIColor.black
            ]
            NSString(string: "HELLO WORLD").draw(at: CGPoint(x: 100, y: 350), withAttributes: attrs)
        }
        view.setImage(image, resetZoom: true)
        view.layoutIfNeeded()

        let analysis = try await LiveText.analyze(image)
        view.setLiveTextAnalysis(analysis)
        view.layoutIfNeeded()

        let taps = (view.gestureRecognizers ?? []).compactMap { $0 as? UITapGestureRecognizer }
        let doubleTapGR = try XCTUnwrap(taps.first { $0.numberOfTapsRequired == 2 })
        let singleTapGR = try XCTUnwrap(taps.first { $0.numberOfTapsRequired == 1 })
        let doubleDelegate = try XCTUnwrap(doubleTapGR.delegate)
        let singleDelegate = try XCTUnwrap(singleTapGR.delegate)

        func collectRecognizers(in root: UIView) -> [UIGestureRecognizer] {
            (root.gestureRecognizers ?? []) + root.subviews.flatMap { collectRecognizers(in: $0) }
        }

        // VisionKit installs its overlay recognizers asynchronously after `analysis` is set.
        // Note: the non-empty assertions below pin VisionKit's current recognizer placement under
        // `imageView` and may need relaxing if a future OS moves them.
        var liveTextTaps: [UITapGestureRecognizer] = []
        var liveTextLongPresses: [UILongPressGestureRecognizer] = []
        let deadline = ContinuousClock.now + .seconds(2)
        while ContinuousClock.now < deadline {
            let imageViewRecognizers = collectRecognizers(in: view.imageView)
            liveTextTaps = imageViewRecognizers.compactMap { $0 as? UITapGestureRecognizer }
            liveTextLongPresses = imageViewRecognizers.compactMap { $0 as? UILongPressGestureRecognizer }
            if !liveTextTaps.isEmpty, !liveTextLongPresses.isEmpty { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        XCTAssertFalse(liveTextTaps.isEmpty, "Expected VisionKit tap recognizers inside imageView")
        XCTAssertFalse(liveTextLongPresses.isEmpty, "Expected VisionKit long-press recognizers inside imageView")

        for tap in liveTextTaps {
            XCTAssertEqual(doubleDelegate.gestureRecognizer?(doubleTapGR, shouldBeRequiredToFailBy: tap), true,
                           "Double-tap zoom should take priority over VisionKit tap \(tap)")
            XCTAssertEqual(singleDelegate.gestureRecognizer?(singleTapGR, shouldBeRequiredToFailBy: tap), true,
                           "Single-tap chrome toggle should arbitrate VisionKit tap \(tap)")
        }
        for longPress in liveTextLongPresses {
            XCTAssertEqual(doubleDelegate.gestureRecognizer?(doubleTapGR, shouldBeRequiredToFailBy: longPress), false,
                           "Double-tap zoom must not block VisionKit long-press \(longPress)")
            XCTAssertEqual(singleDelegate.gestureRecognizer?(singleTapGR, shouldBeRequiredToFailBy: longPress), false,
                           "Single-tap chrome toggle must not block VisionKit long-press \(longPress)")
        }
    }
}
