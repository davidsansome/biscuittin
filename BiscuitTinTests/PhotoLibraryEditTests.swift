import AVFoundation
import ImageIO
import Photos
import UniformTypeIdentifiers
import XCTest
@testable import BiscuitTin

/// Edits saved through the real photo library. Off by default, because they need access to it
/// and leave photos behind: iOS asks a person before anything can be deleted. Run in a simulator
/// that has photo access granted, with `TEST_RUNNER_PHOTO_LIBRARY_TESTS=1`.
final class PhotoLibraryEditTests: XCTestCase {
    private let editor = LocalAssetEditor()

    override func setUpWithError() throws {
        #if targetEnvironment(simulator)
        try XCTSkipUnless(ProcessInfo.processInfo.environment["PHOTO_LIBRARY_TESTS"] == "1")
        try XCTSkipUnless(PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized)
        #else
        throw XCTSkip("never run against a person's own library")
        #endif
    }

    func testPhotoEditsStartFromTheOriginalAndRevert() async throws {
        for type in [UTType.jpeg, .heic] {
            let id = try await add(still: try LivePhotoFixture.makeStill(type: type, identifier: nil), video: nil)
            try await checkEditing(id, original: CGSize(width: 1200, height: 900))
        }
    }

    func testLivePhotoStaysLive() async throws {
        let identifier = UUID().uuidString
        let video = try await LivePhotoFixture.makeVideo(identifier: identifier)
        let id = try await add(still: try LivePhotoFixture.makeStill(type: .jpeg, identifier: identifier), video: video)
        XCTAssertTrue(fetch(id).mediaSubtypes.contains(.photoLive))
        try await checkEditing(id, original: CGSize(width: 1200, height: 900))
        XCTAssertTrue(fetch(id).mediaSubtypes.contains(.photoLive))
    }

    /// What backup and sharing read: both halves, the edited versions once there are any.
    func testExportedHalvesStillPairAfterAnEdit() async throws {
        let identifier = UUID().uuidString
        let video = try await LivePhotoFixture.makeVideo(identifier: identifier)
        let id = try await add(still: try LivePhotoFixture.makeStill(type: .jpeg, identifier: identifier), video: video)
        let exporter = LocalAssetExporter()

        let before = try await exporter.exportMotion(asset: fetch(id))
        _ = try await ShareService.livePhoto(still: try await exporter.export(asset: fetch(id)).fileURL,
                                             motion: before.fileURL)

        try await editor.applyRotation(asset: fetch(id), clockwise: true, rotator: LivePhotoRotator())

        let after = try await exporter.exportMotion(asset: fetch(id))
        XCTAssertNotEqual(after.sha1Hex, before.sha1Hex)
        _ = try await ShareService.livePhoto(still: try await exporter.export(asset: fetch(id)).fileURL,
                                             motion: after.fileURL)
    }

    private func checkEditing(_ id: String, original: CGSize) async throws {
        let opened = try await editor.beginEditing(fetch(id))
        XCTAssertNil(opened.recipe)
        XCTAssertTrue(opened.startsFromOriginal)

        // An odd-sized crop with everything else in play.
        var recipe = EditRecipe(quarterTurns: 1, straighten: 7,
                                adjustments: ColorAdjustments(exposure: 20, warmth: 30))
        recipe.crop = CropArea(centerX: 0.5, centerY: 0.5, width: 0.5013, height: 0.4021)
        let expected = recipe.outputSize(for: original)
        try await editor.apply(recipe, to: opened.asset, input: opened.input, startsFromOriginal: true)
        XCTAssertEqual(size(id), expected)
        XCTAssertTrue(fetch(id).hasAdjustments)

        // Reopening gives back the recipe and the untouched original.
        let reopened = try await editor.beginEditing(fetch(id))
        XCTAssertEqual(reopened.recipe, recipe)
        XCTAssertEqual(try pixelSize(reopened.input), original)

        // A quick rotation adds to the recipe instead of flattening it.
        let isLive = fetch(id).mediaSubtypes.contains(.photoLive)
        let rotator: any AssetRotator = isLive ? LivePhotoRotator() : ImageRotator()
        try await editor.applyRotation(asset: fetch(id), clockwise: true, rotator: rotator)
        XCTAssertEqual(size(id), CGSize(width: expected.height, height: expected.width))
        let rotated = try await editor.beginEditing(fetch(id))
        XCTAssertEqual(rotated.recipe?.quarterTurns, 2)
        XCTAssertEqual(rotated.recipe?.adjustments, recipe.adjustments)

        // Resetting everything brings the original back.
        try await editor.apply(EditRecipe(), to: rotated.asset, input: rotated.input, startsFromOriginal: true)
        XCTAssertFalse(fetch(id).hasAdjustments)
        XCTAssertEqual(size(id), original)

        // A quick rotation of an unedited photo can be continued in Edit.
        try await editor.applyRotation(asset: fetch(id), clockwise: false, rotator: rotator)
        let quick = try await editor.beginEditing(fetch(id))
        XCTAssertEqual(quick.recipe, EditRecipe(quarterTurns: 3))
        XCTAssertEqual(try pixelSize(quick.input), original)
    }

    // MARK: - Helpers

    private func fetch(_ id: String) -> PHAsset {
        PHAsset.fetchAssets(withLocalIdentifiers: [id], options: nil).firstObject!
    }

    private func size(_ id: String) -> CGSize {
        let asset = fetch(id)
        return CGSize(width: asset.pixelWidth, height: asset.pixelHeight)
    }

    private func pixelSize(_ input: PHContentEditingInput) throws -> CGSize {
        try CopySource(fileURL: XCTUnwrap(input.fullSizeImageURL), filename: "", captureDate: .now, owner: input).pixelSize
    }

    private func add(still: URL, video: URL?) async throws -> String {
        var id: String?
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            request.addResource(with: .photo, fileURL: still, options: nil)
            if let video { request.addResource(with: .pairedVideo, fileURL: video, options: nil) }
            id = request.placeholderForCreatedAsset?.localIdentifier
        }
        return try XCTUnwrap(id)
    }
}
