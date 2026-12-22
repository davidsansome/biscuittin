import AVFoundation
import PhotosUI
import UIKit

/// The moving half of a Live Photo, laid over its still while it plays (DESIGN.md §23).
///
/// Transparent until there is a frame to show, so the still never gives way to black.
final class LivePhotoMotionView: UIView {
    /// Playback reached the end by itself.
    var onEnd: (() -> Void)?

    private enum Content {
        case livePhoto(PHLivePhotoView)
        case video(AVPlayer, AVPlayerLayer)
    }
    private let content: Content
    private var readiness: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private(set) var isPlaying = false

    init(motion: LivePhotoMotion) {
        switch motion {
        case let .livePhoto(livePhoto):
            let view = PHLivePhotoView()
            view.livePhoto = livePhoto
            view.contentMode = .scaleAspectFill
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            content = .livePhoto(view)
        case let .video(item):
            let player = AVPlayer(playerItem: item)
            player.allowsExternalPlayback = false
            let layer = AVPlayerLayer(player: player)
            // The video is framed slightly differently from its still, so it fills that frame.
            layer.videoGravity = .resizeAspectFill
            content = .video(player, layer)
        }
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        clipsToBounds = true
        alpha = 0

        switch content {
        case let .livePhoto(view):
            view.delegate = self
            addSubview(view)
        case let .video(player, layer):
            self.layer.addSublayer(layer)
            endObserver = NotificationCenter.default.addObserver(
                forName: AVPlayerItem.didPlayToEndTimeNotification, object: player.currentItem, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.finish() }
                }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        switch content {
        case let .livePhoto(view):
            view.frame = bounds
        case let .video(_, layer):
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.frame = bounds
            CATransaction.commit()
        }
    }

    func play() {
        guard !isPlaying else { return }
        isPlaying = true
        switch content {
        case let .livePhoto(view):
            view.startPlayback(with: .full)
            fade(to: 1)
        case let .video(player, layer):
            player.seek(to: .zero)
            player.play()
            readiness = layer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
                guard layer.isReadyForDisplay else { return }
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.isPlaying else { return }
                    self.readiness = nil
                    self.fade(to: 1)
                }
            }
        }
    }

    func stop() {
        guard isPlaying else { return }
        isPlaying = false
        readiness = nil
        fade(to: 0) { [weak self] in
            guard let self, !self.isPlaying else { return }
            switch self.content {
            case let .livePhoto(view): view.stopPlayback()
            case let .video(player, _): player.pause()
            }
        }
    }

    private func finish() {
        guard isPlaying else { return }
        stop()
        onEnd?()
    }

    private func fade(to alpha: CGFloat, completion: (() -> Void)? = nil) {
        UIView.animate(withDuration: 0.2, delay: 0, options: [.beginFromCurrentState]) {
            self.alpha = alpha
        } completion: { _ in completion?() }
    }
}

extension LivePhotoMotionView: PHLivePhotoViewDelegate {
    func livePhotoView(_ livePhotoView: PHLivePhotoView,
                       didEndPlaybackWith playbackStyle: PHLivePhotoViewPlaybackStyle) {
        finish()
    }
}
