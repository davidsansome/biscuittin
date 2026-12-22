import Photos
import UIKit

/// A Live Photo for the share sheet (DESIGN.md §23).
///
/// Apple's own destinations take a `PHLivePhoto` and keep it moving. Other apps can't:
/// `PHLivePhoto` is not something an item provider can write, so they are offered the still's
/// file, exactly as for an ordinary photo.
final class LivePhotoShareItem: NSObject, UIActivityItemSource {
    /// Destinations known to accept a `PHLivePhoto`.
    static let livePhotoActivities: Set<UIActivity.ActivityType> = [.saveToCameraRoll, .message, .airDrop]

    let livePhoto: PHLivePhoto
    let stillURL: URL

    init(livePhoto: PHLivePhoto, stillURL: URL) {
        self.livePhoto = livePhoto
        self.stillURL = stillURL
    }

    func activityViewControllerPlaceholderItem(_ controller: UIActivityViewController) -> Any { stillURL }

    func activityViewController(_ controller: UIActivityViewController,
                                itemForActivityType activityType: UIActivity.ActivityType?) -> Any? {
        guard let activityType, Self.livePhotoActivities.contains(activityType) else { return stillURL }
        return livePhoto
    }
}
