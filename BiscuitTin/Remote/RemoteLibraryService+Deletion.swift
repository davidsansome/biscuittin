import Foundation
import GRDB

extension RemoteLibraryService {

    /// Moves assets to the server's trash. Immich refuses a whole batch if it does not know one
    /// of the ids, so a refused batch is halved until only those are left. They are already
    /// gone, which is what was asked for.
    func trashOnServer(_ ids: [String], client: ImmichClient) async throws {
        guard !ids.isEmpty else { return }
        do {
            try await client.deleteAssets(ids: ids)
        } catch let error as ImmichError where Self.meansUnknownAsset(error) {
            guard ids.count > 1 else { return }
            let middle = ids.count / 2
            try await trashOnServer(Array(ids[..<middle]), client: client)
            try await trashOnServer(Array(ids[middle...]), client: client)
        }
    }

    private static func meansUnknownAsset(_ error: ImmichError) -> Bool {
        switch error {
        // "Not found or no asset.delete access". Any other refusal is about the request.
        case let .rejected(message): message.localizedCaseInsensitiveContains("asset.delete")
        default: false
        }
    }
}
