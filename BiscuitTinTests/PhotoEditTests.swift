import CoreGraphics
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import BiscuitTin

/// Crop, straighten and colour adjustments (DESIGN.md §13.5).
final class PhotoEditTests: XCTestCase {
    private let size = CGSize(width: 120, height: 80)

    // MARK: - Geometry

    func testFourTurnsAndTwoFlipsChangeNothing() {
        var recipe = EditRecipe(crop: CropArea(centerX: 0.4, centerY: 0.6, width: 0.5, height: 0.3))
        recipe.straighten = 5
        let before = recipe
        for _ in 0..<4 { recipe.rotate(clockwise: true) }
        XCTAssertEqual(recipe.crop.centerX, before.crop.centerX, accuracy: 1e-9)
        XCTAssertEqual(recipe.crop.centerY, before.crop.centerY, accuracy: 1e-9)
        XCTAssertEqual(recipe.quarterTurns, 0)
        recipe.rotate(clockwise: true); recipe.rotate(clockwise: false)
        recipe.flip(); recipe.flip()
        XCTAssertEqual(recipe.straighten, 5)
        XCTAssertEqual(recipe.quarterTurns, 0)
        XCTAssertFalse(recipe.isFlipped)
    }

    /// Turning or mirroring must do exactly that to what is on screen, whatever was done before.
    func testTurnsAndFlipsActOnThePictureAsShown() throws {
        let image = try quadrants()
        for flipped in [false, true] {
            for turns in 0..<4 {
                for straighten in [0.0, 12.0] {
                    var recipe = EditRecipe(isFlipped: flipped, quarterTurns: turns, straighten: straighten)
                    let turned = recipe.turnedSize(of: size)
                    recipe.crop = CropArea(centerX: 0.45, centerY: 0.55, width: 0.5, height: 0.5)
                        .constrained(angle: straighten, in: turned)
                    let before = try Pixels(EditRenderer.render(recipe, image: image))
                    let name = "flip \(flipped), turns \(turns), straighten \(straighten)"

                    var rotated = recipe
                    rotated.rotate(clockwise: true)
                    let clockwise = try Pixels(EditRenderer.render(rotated, image: image))
                    XCTAssertEqual(clockwise.width, before.height, name)
                    // Top left goes to top right, and so on round.
                    XCTAssertEqual(clockwise.corners, [before.corners[3], before.corners[0],
                                                       before.corners[1], before.corners[2]], name)
                    var mirrored = recipe
                    mirrored.flip()
                    let flip = try Pixels(EditRenderer.render(mirrored, image: image))
                    XCTAssertEqual(flip.corners, [before.corners[1], before.corners[0],
                                                  before.corners[3], before.corners[2]], name)
                }
            }
        }
    }

    func testCropKeepsTheRightPart() throws {
        let recipe = EditRecipe(crop: CropArea(centerX: 0.75, centerY: 0.25, width: 0.5, height: 0.5))
        let result = try Pixels(EditRenderer.render(recipe, image: quadrants()))
        XCTAssertEqual([result.width, result.height], [60, 40])
        XCTAssertEqual(Set(result.corners), ["green"], "the top right quarter is green")
    }

    func testStraighteningLeavesNoBlankCorners() throws {
        let white = try solid(1, 1, 1)
        for angle in [-45.0, -10, 0.1, 3, 30, 45] {
            for turns in 0..<2 {
                var recipe = EditRecipe(quarterTurns: turns, straighten: angle)
                recipe.crop = recipe.crop.constrained(angle: angle, in: recipe.turnedSize(of: size))
                XCTAssertEqual(Set(try Pixels(EditRenderer.render(recipe, image: white)).corners), ["white"],
                               "\(angle)°")
            }
        }
    }

    func testConstrainedAndLimitedCropsAlwaysFit() {
        var random = SystemRandomNumberGenerator()
        for _ in 0..<2000 {
            let angle = Double.random(in: -45...45, using: &random)
            func crop(_ range: ClosedRange<Double>) -> CropArea {
                CropArea(centerX: .random(in: range, using: &random), centerY: .random(in: range, using: &random),
                         width: .random(in: 0.05...1.6, using: &random), height: .random(in: 0.05...1.6, using: &random))
            }
            let start = crop(-0.5...1.5)
            let fitted = start.constrained(angle: angle, in: size)
            XCTAssertTrue(fitted.fits(angle: angle, in: size))
            XCTAssertEqual(fitted.ratio(in: size), start.ratio(in: size), accuracy: 1e-6)
            for keepingShape in [true, false] {
                let limited = fitted.limited(towards: crop(-0.5...1.5), keepingShape: keepingShape,
                                             angle: angle, in: size)
                XCTAssertTrue(limited.fits(angle: angle, in: size))
            }
        }
    }

    // MARK: - Editing

    @MainActor
    private func makeModel() -> EditModel {
        let stub = AssetStub(id: AssetID(raw: "x"), captureDate: .now, hasLocal: true, hasRemote: false,
                             kind: .image, durationSeconds: 0, pixelWidth: 4000, pixelHeight: 3000,
                             latitude: .nan, longitude: .nan)
        let resolver = PHAssetResolver(), exporter = LocalAssetExporter()
        let remote = RemoteLibraryService(
            database: AppDatabase(fileURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("edit-\(UUID().uuidString).sqlite")),
            session: ImmichAuthSession(defaults: UserDefaults(suiteName: "edit-\(UUID())")!),
            resolver: resolver, exporter: exporter)
        let copies = PhotoCopyService(resolver: resolver, exporter: exporter, remoteLibrary: remote)
        return EditModel(stub: stub, edits: PhotoEditService(editor: LocalAssetEditor(), copies: copies),
                         isReadOnly: false)
    }

    @MainActor
    func testStraighteningBackRestoresTheCrop() {
        let model = makeModel()
        model.setStraighten(20)
        XCTAssertLessThan(model.recipe.crop.width, 0.9)
        model.rotate(clockwise: true)
        model.setStraighten(0)
        XCTAssertEqual(model.recipe.crop, .full)
    }

    @MainActor
    func testTryingShapesDoesNotShrinkTheCrop() {
        let model = makeModel()
        for aspect in [CropAspect.square, .sixteenNine, .fourThree, .square, .original] { model.setAspect(aspect) }
        XCTAssertEqual(model.recipe.crop.width, 1, accuracy: 1e-9)
        XCTAssertEqual(model.recipe.crop.height, 1, accuracy: 1e-9)
        model.setAspect(.sixteenNine)
        XCTAssertEqual(model.recipe.outputSize(for: CGSize(width: 4000, height: 3000)), CGSize(width: 4000, height: 2250))
        model.setPortrait(true)
        XCTAssertEqual(model.recipe.crop.height, 1, accuracy: 1e-9)
        model.resetGeometry()
        XCTAssertFalse(model.hasChanges)
    }

    // MARK: - Colour

    func testNoAdjustmentChangesNoColour() {
        let color = ColorAdjustments().apply(0.2, 0.5, 0.8)
        XCTAssertEqual(color.0, 0.2, accuracy: 1e-9)
        XCTAssertEqual(color.2, 0.8, accuracy: 1e-9)
    }

    func testBrightnessNeverReverses() {
        for shadows in [-100, 0, 100] {
            for highlights in [-100, 0, 100] {
                for contrast in [-100, 0, 100] {
                    for exposure in [-100, 0, 100] {
                        let adjustments = ColorAdjustments(exposure: exposure, highlights: highlights,
                                                           shadows: shadows, contrast: contrast)
                        var last = -1.0
                        for step in 0...100 {
                            let grey = Double(step) / 100
                            let (r, g, b) = adjustments.apply(grey, grey, grey)
                            XCTAssertEqual(r, g, accuracy: 0.001, "grey must stay grey")
                            XCTAssertEqual(g, b, accuracy: 0.001)
                            XCTAssertGreaterThanOrEqual(g, last - 1e-9, "\(adjustments) at \(grey)")
                            last = g
                        }
                    }
                }
            }
        }
    }

    func testEachAdjustmentGoesTheRightWay() {
        func apply(_ change: (inout ColorAdjustments) -> Void, _ color: (Double, Double, Double)) -> (Double, Double, Double) {
            var adjustments = ColorAdjustments()
            change(&adjustments)
            return adjustments.apply(color.0, color.1, color.2)
        }
        let grey = (0.5, 0.5, 0.5), dark = (0.15, 0.15, 0.15), bright = (0.85, 0.85, 0.85)
        XCTAssertGreaterThan(apply({ $0.exposure = 50 }, grey).1, 0.55)
        XCTAssertLessThan(apply({ $0.exposure = -50 }, grey).1, 0.45)
        XCTAssertGreaterThan(apply({ $0.shadows = 100 }, dark).1, 0.2)
        XCTAssertEqual(apply({ $0.shadows = 100 }, bright).1, 0.85, accuracy: 0.01, "shadows leave bright areas")
        XCTAssertLessThan(apply({ $0.highlights = -100 }, bright).1, 0.8)
        XCTAssertEqual(apply({ $0.highlights = -100 }, dark).1, 0.15, accuracy: 0.01, "highlights leave dark areas")
        XCTAssertLessThan(apply({ $0.contrast = 100 }, dark).1, 0.1)
        let warm = apply({ $0.warmth = 100 }, grey)
        XCTAssertGreaterThan(warm.0, warm.2 + 0.1)
        let magenta = apply({ $0.tint = 100 }, grey)
        XCTAssertGreaterThan(magenta.0, magenta.1 + 0.05)
        let mono = apply({ $0.saturation = -100 }, (0.9, 0.3, 0.1))
        XCTAssertEqual(mono.0, mono.2, accuracy: 0.001)
    }

    func testAutoBrightensDarkPhotosAndLeavesGoodOnesAlone() {
        let dark = ColorAdjustments.automatic(for: (0..<1000).map { Double($0) / 1000 * 0.3 })
        XCTAssertGreaterThan(dark.exposure, 10)
        let good = ColorAdjustments.automatic(for: (0..<1000).map { Double($0) / 1000 * 0.94 })
        XCTAssertLessThan(abs(good.exposure), 5)
        XCTAssertLessThan(good.contrast, 5)
    }

    /// The lookup table and the function must agree, with colours converted correctly.
    func testRendererMatchesTheColourFunction() throws {
        let adjustments = ColorAdjustments(exposure: 30, highlights: -20, shadows: 40, contrast: 20,
                                           saturation: 30, warmth: 25, tint: -10)
        let space = CGColorSpace(name: CGColorSpace.displayP3)!
        for color in [(0.5, 0.5, 0.5), (0.8, 0.4, 0.2), (0.1, 0.3, 0.2), (0.0, 0.0, 0.0)] {
            let image = try solid(color.0, color.1, color.2, space: space)
            let rendered = try Pixels(EditRenderer.render(EditRecipe(adjustments: adjustments), image: image))
            let expected = adjustments.apply(color.0, color.1, color.2)
            let actual = rendered.color(60, 40)
            XCTAssertEqual(actual.0, expected.0, accuracy: 0.025, "\(color)")
            XCTAssertEqual(actual.1, expected.1, accuracy: 0.025, "\(color)")
            XCTAssertEqual(actual.2, expected.2, accuracy: 0.025, "\(color)")
        }
    }

    // MARK: - Saving

    func testSavedEditRoundTripsAndIgnoresOthers() throws {
        let edit = SavedEdit(recipe: EditRecipe(quarterTurns: 1, adjustments: ColorAdjustments(warmth: 9)),
                             startsFromOriginal: true)
        let data = try JSONEncoder().encode(edit)
        XCTAssertEqual(SavedEdit.decode(formatIdentifier: SavedEdit.formatIdentifier, formatVersion: "1", data: data), edit)
        XCTAssertNil(SavedEdit.decode(formatIdentifier: "com.apple.photo", formatVersion: "1", data: data))
        XCTAssertNil(SavedEdit.decode(formatIdentifier: SavedEdit.formatIdentifier, formatVersion: "2", data: data))
    }

    func testWrittenFileIsUprightAndKeepsItsMetadata() throws {
        let source = try writeSource(orientation: .right)
        defer { try? FileManager.default.removeItem(at: source) }
        let recipe = EditRecipe(crop: CropArea(centerX: 0.5, centerY: 0.25, width: 1, height: 0.5))
        for type in [UTType.jpeg, .heic] {
            let url = try EditRenderer.write(recipe, source: source, type: type, keepsIdentity: true)
            defer { try? FileManager.default.removeItem(at: url) }
            let file = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            XCTAssertEqual(CGImageSourceGetType(file) as String?, type.identifier)
            let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(file, 0, nil) as? [CFString: Any])
            // 120 × 80 stored on its side is shown as 80 × 120; half of that is kept.
            XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, 80)
            XCTAssertEqual(properties[kCGImagePropertyPixelHeight] as? Int, 60)
            XCTAssertEqual(properties[kCGImagePropertyOrientation] as? Int ?? 1, 1)
            let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
            XCTAssertEqual(exif?[kCGImagePropertyExifDateTimeOriginal] as? String, "2024:05:06 07:08:09")
            XCTAssertNotEqual(properties[kCGImagePropertyHasAlpha] as? Bool, true)
        }
    }

    func testUnsavedEditCarriesIntoResizedCopies() async throws {
        let source = try CopySource(fileURL: writeSource(orientation: .up), filename: "a.jpg", captureDate: .now)
        let renderer = ImageCopyRenderer(source: source)
        let recipe = EditRecipe(crop: CropArea(centerX: 0.75, centerY: 0.25, width: 0.5, height: 0.5))
        var settings = CopySettings()
        settings.longEdge = 30
        settings.format = .png
        let copy = try await renderer.render(settings, edit: recipe)
        XCTAssertEqual(copy.pixelSize, CGSize(width: 30, height: 20))
        let pixels = try Pixels(XCTUnwrap(copy.preview.cgImage))
        XCTAssertEqual([pixels.width, pixels.height], [30, 20])
        XCTAssertEqual(Set(pixels.corners), ["green"])
        let plain = try await renderer.render(settings, edit: EditRecipe())
        XCTAssertEqual(try Pixels(XCTUnwrap(plain.preview.cgImage)).corners.first, "red", "the edit must not stick")
    }

    func testNewPhotoName() {
        XCTAssertEqual(PhotoEditService.newPhotoName(for: "IMG_1.HEIC", type: .heic), "IMG_1-edited.heic")
        XCTAssertEqual(PhotoEditService.newPhotoName(for: "", type: .jpeg), "Photo-edited.jpg")
    }

    // MARK: - Helpers

    /// Red, green, blue and white, clockwise from the top left.
    private func quadrants() throws -> CGImage {
        let context = try makeContext(CGColorSpace(name: CGColorSpace.sRGB)!)
        // Core Graphics draws from the bottom up.
        for (rect, color) in [(CGRect(x: 0, y: 40, width: 60, height: 40), CGColor(red: 1, green: 0, blue: 0, alpha: 1)),
                              (CGRect(x: 60, y: 40, width: 60, height: 40), CGColor(red: 0, green: 1, blue: 0, alpha: 1)),
                              (CGRect(x: 60, y: 0, width: 60, height: 40), CGColor(red: 0, green: 0, blue: 1, alpha: 1)),
                              (CGRect(x: 0, y: 0, width: 60, height: 40), CGColor(red: 1, green: 1, blue: 1, alpha: 1))] {
            context.setFillColor(color)
            context.fill(rect)
        }
        return try XCTUnwrap(context.makeImage())
    }

    private func solid(_ r: Double, _ g: Double, _ b: Double,
                       space: CGColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!) throws -> CGImage {
        let context = try makeContext(space)
        context.setFillColor(CGColor(colorSpace: space, components: [r, g, b, 1])!)
        context.fill(CGRect(origin: .zero, size: size))
        return try XCTUnwrap(context.makeImage())
    }

    private func makeContext(_ space: CGColorSpace) throws -> CGContext {
        try XCTUnwrap(CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    }

    private func writeSource(orientation: CGImagePropertyOrientation) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try quadrants(), [
            kCGImagePropertyOrientation: orientation.rawValue,
            kCGImageDestinationLossyCompressionQuality: 1,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2024:05:06 07:08:09"]
        ] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }
}

private struct Pixels {
    let width: Int
    let height: Int
    private let data: [UInt8]

    init(_ image: CGImage) throws {
        width = image.width
        height = image.height
        var data = [UInt8](repeating: 0, count: width * height * 4)
        let space = image.colorSpace?.name == CGColorSpace.displayP3
            ? CGColorSpace(name: CGColorSpace.displayP3)! : CGColorSpace(name: CGColorSpace.sRGB)!
        let context = try XCTUnwrap(CGContext(data: &data, width: width, height: height, bitsPerComponent: 8,
                                              bytesPerRow: width * 4, space: space,
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        self.data = data
    }

    func color(_ x: Int, _ y: Int) -> (Double, Double, Double) {
        let i = (y * width + x) * 4
        return (Double(data[i]) / 255, Double(data[i + 1]) / 255, Double(data[i + 2]) / 255)
    }

    /// Named colours just inside each corner, clockwise from the top left.
    var corners: [String] {
        [(2, 2), (width - 3, 2), (width - 3, height - 3), (2, height - 3)].map { x, y in
            let c = color(x, y)
            switch (c.0 > 0.5, c.1 > 0.5, c.2 > 0.5) {
            case (true, true, true): return "white"
            case (true, false, false): return "red"
            case (false, true, false): return "green"
            case (false, false, true): return "blue"
            default: return "other"
            }
        }
    }
}
