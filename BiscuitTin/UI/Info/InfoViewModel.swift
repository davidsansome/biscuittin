import SwiftUI

/// Backs the info panel.
///
/// `prefetch` runs as soon as a page becomes current, so the panel normally has every field before
/// it is dragged into view. Anything slower (an original that is only in iCloud, the place name)
/// waits for `load`, and is held back while the panel is moving so rows never appear mid-animation.
@MainActor
final class InfoViewModel: ObservableObject {
    @Published private(set) var metadata: AssetMetadata
    @Published private(set) var isPlacePending = true

    /// While true, new values are kept aside; setting it false applies them.
    var holdsUpdates = false {
        didSet {
            guard !holdsUpdates, let held else { return }
            self.held = nil
            withAnimation { apply(held) }
        }
    }

    private struct Snapshot {
        var metadata: AssetMetadata
        var isPlacePending: Bool
    }

    private let stub: AssetStub
    private let resolveAsset: () async -> Asset?
    private let metadataService: MetadataService
    private var held: Snapshot?
    private var prefetchTask: Task<(asset: Asset, isComplete: Bool)?, Never>?
    private var loadTask: Task<Void, Never>?

    init(stub: AssetStub, resolveAsset: @escaping () async -> Asset?, metadataService: MetadataService) {
        self.stub = stub
        self.resolveAsset = resolveAsset
        self.metadataService = metadataService
        self.metadata = AssetMetadata(stub: stub)
    }

    /// Reads everything already on the device. Never touches the network, because it runs for
    /// every page the user looks at.
    func prefetch() {
        guard prefetchTask == nil else { return }
        prefetchTask = Task {
            guard let asset = await resolveAsset() else { return nil }
            let result = await metadataService.metadata(for: asset, allowsNetwork: false)
            publish(result.metadata, isPlacePending: true)
            return (asset, result.isComplete)
        }
    }

    /// Fetches what `prefetch` could not. Called once the user asks for the panel.
    func load() {
        guard loadTask == nil else { return }
        prefetch()
        loadTask = Task {
            var latest = metadata
            if let (asset, isComplete) = await prefetchTask?.value {
                latest = current
                if !isComplete {
                    latest = await metadataService.metadata(for: asset, allowsNetwork: true).metadata
                    publish(latest, isPlacePending: true)
                }
            }
            if let coordinate = latest.coordinate {
                latest.placeName = await metadataService.placeName(for: coordinate)
            }
            publish(latest, isPlacePending: false)
        }
    }

    private var current: AssetMetadata { held?.metadata ?? metadata }

    private func publish(_ metadata: AssetMetadata, isPlacePending: Bool) {
        let snapshot = Snapshot(metadata: metadata, isPlacePending: isPlacePending)
        if holdsUpdates {
            held = snapshot
        } else {
            apply(snapshot)
        }
    }

    private func apply(_ snapshot: Snapshot) {
        metadata = snapshot.metadata
        isPlacePending = snapshot.isPlacePending
    }

    var title: String {
        switch stub.kind {
        case .video: return "Video"
        case .livePhoto: return "Live Photo"
        case .image: return "Photo"
        }
    }
}
