import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import BiscuitTin

/// Resized copies (DESIGN.md §13.5).
final class ResizedCopyTests: XCTestCase {

    // MARK: - Sizes

    func testFittingKeepsShapeAndNeverEnlarges() {
        let source = CGSize(width: 4032, height: 3024)
        XCTAssertEqual(CopySize.fitting(source, longEdge: 2048), CGSize(width: 2048, height: 1536))
        XCTAssertEqual(CopySize.fitting(source, longEdge: 9000), source)
        XCTAssertEqual(CopySize.fitting(CGSize(width: 3024, height: 4032), longEdge: 2048),
                       CGSize(width: 1536, height: 2048))
        XCTAssertEqual(CopySize.fitting(CGSize(width: 10_000, height: 10), longEdge: 100),
                       CGSize(width: 100, height: 1), "a thin image must keep at least one pixel")
    }

    func testStopsEndAtSourceAndIncludeTypedSize() {
        let source = CGSize(width: 3024, height: 1800)
        XCTAssertEqual(CopySize.stops(for: source, including: 1000),
                       [640, 1000, 1024, 1280, 1600, 1920, 2048, 2560, 3024])
        XCTAssertEqual(CopySize.stops(for: source, including: 8000).last, 3024)
        XCTAssertEqual(CopySize.stops(for: CGSize(width: 300, height: 200), including: 2048), [300])
    }

    func testTypedSizeIsExactInTheTypedDirection() {
        let source = CGSize(width: 4032, height: 3024)
        let byWidth = CopySize.longEdge(fittingWidth: 1000, height: nil, source: source)!
        XCTAssertEqual(CopySize.fitting(source, longEdge: byWidth).width, 1000)
        let byHeight = CopySize.longEdge(fittingWidth: nil, height: 1000, source: source)!
        XCTAssertEqual(CopySize.fitting(source, longEdge: byHeight).height, 1000)
        let both = CopySize.longEdge(fittingWidth: 1000, height: 300, source: source)!
        XCTAssertEqual(CopySize.fitting(source, longEdge: both), CGSize(width: 400, height: 300))
        XCTAssertEqual(CopySize.longEdge(fittingWidth: 99_999, height: nil, source: source), 4032)
        XCTAssertNil(CopySize.longEdge(fittingWidth: nil, height: nil, source: source))
        XCTAssertNil(CopySize.longEdge(fittingWidth: 0, height: nil, source: source))
    }

    // MARK: - Fitting under a limit

    /// Stand-in encoder: size grows with pixels and quality.
    private func fakeEncode(_ edge: Int, _ quality: Int) -> Data {
        Data(count: edge * edge * quality / 1000)
    }

    func testLimitPrefersQualityBeforeShrinking() throws {
        let limit = fakeEncode(1000, 70).count
        let result = try CopyLimitSearch.best(byteLimit: limit, longEdge: 1000, hasQuality: true,
                                              encode: fakeEncode)
        XCTAssertEqual(result.longEdge, 1000)
        XCTAssertEqual(result.quality, 70, "must be the highest quality that fits")
    }

    func testLimitShrinksWhenLowestQualityIsTooBig() throws {
        let result = try CopyLimitSearch.best(byteLimit: 10_000, longEdge: 1000, hasQuality: true,
                                              encode: fakeEncode)
        XCTAssertLessThan(result.longEdge, 1000)
        XCTAssertGreaterThan(result.longEdge, 400, "should not shrink far past what is needed")
        XCTAssertLessThanOrEqual(result.data.count, 10_000)
    }

    func testLimitShrinksLosslessFormats() throws {
        let result = try CopyLimitSearch.best(byteLimit: 50_000, longEdge: 1000, hasQuality: false,
                                              encode: fakeEncode)
        XCTAssertLessThanOrEqual(result.data.count, 50_000)
        XCTAssertLessThan(result.longEdge, 1000)
    }

    func testImpossibleLimitReturnsSmallestAttempt() throws {
        let result = try CopyLimitSearch.best(byteLimit: 1, longEdge: 1000, hasQuality: true) { edge, _ in
            Data(count: 500 + edge)
        }
        XCTAssertGreaterThan(result.data.count, 1)
        XCTAssertEqual(result.longEdge, CopySettings.minimumLongEdge)
    }

    // MARK: - Settings

    func testLocationChoiceIsNotRemembered() throws {
        let defaults = UserDefaults(suiteName: "ResizedCopyTests")!
        defer { defaults.removePersistentDomain(forName: "ResizedCopyTests") }
        let app = AppSettings(defaults: defaults)
        XCTAssertEqual(app.copySettings, CopySettings())

        var settings = CopySettings()
        settings.format = .heic
        settings.quality = 55
        settings.longEdge = 1000
        settings.byteLimit = 2_000_000
        settings.removesLocation = false
        app.copySettings = settings

        let restored = app.copySettings
        XCTAssertTrue(restored.removesLocation)
        XCTAssertEqual(restored.heicQuality, 55)
        XCTAssertEqual(restored.jpegQuality, 80, "each format keeps its own quality")
        XCTAssertEqual(restored.longEdge, 1000)
        XCTAssertEqual(restored.byteLimit, 2_000_000)
    }

    func testFilename() {
        let size = CGSize(width: 2048, height: 1536)
        XCTAssertEqual(PhotoCopyService.filename(for: "IMG_1234.HEIC", size: size, format: .jpeg),
                       "IMG_1234-2048x1536.jpg")
        XCTAssertEqual(PhotoCopyService.filename(for: "../../a/b.c.png", size: size, format: .png),
                       "b.c-2048x1536.png")
        XCTAssertEqual(PhotoCopyService.filename(for: "", size: size, format: .heic),
                       "Photo-2048x1536.heic")
    }

    func testFileSizesNeverLookSmallerThanTheyAre() {
        XCTAssertEqual(ResizePanel.bytes(1_000_000), "1 MB")
        XCTAssertNotEqual(ResizePanel.bytes(1_000_001), "1 MB")
        XCTAssertNotEqual(ResizePanel.bytes(1_040_000), "1 MB")
    }

    // MARK: - Real encoding

    func testEveryFormatHasTheExactSizeAndType() async throws {
        let source = try makeSource(width: 1001, height: 667)
        let renderer = ImageCopyRenderer(source: source)
        for format in CopyFormat.allCases {
            var settings = CopySettings()
            settings.longEdge = 500
            settings.format = format
            let copy = try await renderer.render(settings)
            let (type, properties) = try inspect(copy.data)
            XCTAssertEqual(type, format.type.identifier)
            XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, 500)
            XCTAssertEqual(properties[kCGImagePropertyPixelHeight] as? Int, 333)
            XCTAssertEqual(copy.pixelSize, CGSize(width: 500, height: 333))
            XCTAssertEqual(copy.quality == nil, format == .png)
        }
    }

    func testLowerQualityIsSmallerAndLimitIsMet() async throws {
        let renderer = ImageCopyRenderer(source: try makeSource(width: 1200, height: 800))
        var settings = CopySettings()
        settings.quality = 90
        let high = try await renderer.render(settings)
        settings.quality = 30
        let low = try await renderer.render(settings)
        XCTAssertLessThan(low.data.count, high.data.count)

        for format in CopyFormat.allCases {
            settings.format = format
            settings.byteLimit = low.data.count / 3
            let limited = try await renderer.render(settings)
            XCTAssertLessThanOrEqual(limited.data.count, low.data.count / 3, format.title)
            XCTAssertTrue(limited.fitsLimit)
        }
    }

    /// A sideways camera photo must come out upright, with no orientation flag left to turn it
    /// a second time.
    func testOrientationIsBakedIn() async throws {
        let source = try makeSource(width: 600, height: 400, orientation: .right)
        XCTAssertEqual(source.pixelSize, CGSize(width: 400, height: 600))
        var settings = CopySettings()
        settings.longEdge = 300
        let copy = try await ImageCopyRenderer(source: source).render(settings)
        let (_, properties) = try inspect(copy.data)
        XCTAssertEqual(properties[kCGImagePropertyPixelWidth] as? Int, 200)
        XCTAssertEqual(properties[kCGImagePropertyPixelHeight] as? Int, 300)
        XCTAssertEqual(properties[kCGImagePropertyOrientation] as? UInt32 ?? 1, 1)
    }

    func testLocationIsRemovedUnlessAskedFor() async throws {
        let source = try makeSource(width: 400, height: 300)
        XCTAssertTrue(source.hasLocation)
        let renderer = ImageCopyRenderer(source: source)
        for format in CopyFormat.allCases {
            var settings = CopySettings()
            settings.format = format
            let stripped = try inspect(try await renderer.render(settings).data).properties
            XCTAssertNil(stripped[kCGImagePropertyGPSDictionary], format.title)
            let iptc = stripped[kCGImagePropertyIPTCDictionary] as? [CFString: Any]
            XCTAssertNil(iptc?[kCGImagePropertyIPTCCity], format.title)

            settings.removesLocation = false
            let kept = try inspect(try await renderer.render(settings).data).properties
            XCTAssertNotNil(kept[kCGImagePropertyGPSDictionary], format.title)
        }
        var settings = CopySettings()
        settings.format = .jpeg
        let exif = try inspect(try await renderer.render(settings).data)
            .properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        XCTAssertEqual(exif?[kCGImagePropertyExifDateTimeOriginal] as? String, "2026:01:02 03:04:05",
                       "the capture date must survive")
    }

    func testTransparencyBecomesWhiteInJPEG() async throws {
        let source = try makeSource(width: 64, height: 64, type: .png, transparent: true)
        let copy = try await ImageCopyRenderer(source: source).render(CopySettings())
        let pixel = try centrePixel(of: copy.preview.cgImage!)
        XCTAssertTrue(pixel.allSatisfy { $0 > 250 }, "\(pixel)")
    }

    func testSourceFileIsUntouchedThenDeleted() async throws {
        var source: CopySource? = try makeSource(width: 400, height: 300)
        let url = source!.fileURL
        let before = try withExtendedLifetime(source) { _ in try Data(contentsOf: url) }
        _ = try await ImageCopyRenderer(source: source!).render(CopySettings())
        XCTAssertEqual(try withExtendedLifetime(source) { _ in try Data(contentsOf: url) }, before)
        source = nil
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    /// A photo with no local file is downloaded, and nothing on the server is changed. A
    /// partner's photos (§22) take this path too.
    func testServerOnlyPhotoIsOnlyRead() async throws {
        let fixture = try makeSource(width: 800, height: 600)
        let bytes = try withExtendedLifetime(fixture) { try Data(contentsOf: $0.fileURL) }
        let recorder = RequestRecorder()
        await recorder.stub(path: "/api/assets/r1", json: """
            {"id":"r1","type":"IMAGE","checksum":"qg==","originalFileName":"../IMG_9.JPG",
             "localDateTime":"2026-08-18T10:00:00.000Z","fileCreatedAt":"2026-08-17T23:00:00.000Z",
             "width":800,"height":600,"duration":"0:00:00.00000","isTrashed":false}
            """)
        await recorder.stub(path: "/api/assets/r1/original", data: bytes)
        let client = ImmichClient(baseURL: URL(string: "https://s.example.com")!,
                                  session: StubURLProtocol.makeSession(recorder),
                                  tokenProvider: { "tok" })
        let databaseURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("copies-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: databaseURL) }
        let remote = RemoteLibraryService(
            database: AppDatabase(fileURL: databaseURL),
            session: ImmichAuthSession(defaults: UserDefaults(suiteName: "copies-\(UUID())")!),
            resolver: PHAssetResolver(), exporter: LocalAssetExporter(),
            clientProvider: { client })
        let service = PhotoCopyService(resolver: PHAssetResolver(), exporter: LocalAssetExporter(),
                                       remoteLibrary: remote)
        let stub = AssetStub(id: .remote("r1"), captureDate: Date(timeIntervalSince1970: 1_000),
                             hasLocal: false, hasRemote: true, kind: .image, durationSeconds: 0,
                             pixelWidth: 800, pixelHeight: 600, latitude: .nan, longitude: .nan)

        let source = try await service.source(
            for: Asset(id: stub.id, facets: [.remote(immichID: "r1")], stub: stub))

        XCTAssertEqual(source.filename, "IMG_9.JPG")
        XCTAssertEqual(source.pixelSize, CGSize(width: 800, height: 600))
        XCTAssertEqual(try withExtendedLifetime(source) { try Data(contentsOf: $0.fileURL) }, bytes)
        let methods = await recorder.requests.map(\.method)
        XCTAssertEqual(Set(methods), ["GET"])
    }

    // MARK: - Fixtures

    private func makeSource(width: Int, height: Int, type: UTType = .jpeg,
                            orientation: CGImagePropertyOrientation = .up,
                            transparent: Bool = false) throws -> CopySource {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        if !transparent {
            // Fixed pseudo-random blocks: enough detail for quality to matter.
            var seed: UInt32 = 7
            for y in stride(from: 0, to: height, by: 5) {
                for x in stride(from: 0, to: width, by: 5) {
                    seed = seed &* 1_664_525 &+ 1_013_904_223
                    context.setFillColor(red: CGFloat(seed >> 24) / 255, green: CGFloat((seed >> 16) & 255) / 255,
                                         blue: CGFloat(x) / CGFloat(width), alpha: 1)
                    context.fill(CGRect(x: x, y: y, width: 5, height: 5))
                }
            }
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("copy-test-\(UUID().uuidString)")
        let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, [
            kCGImagePropertyOrientation: orientation.rawValue,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:01:02 03:04:05"],
            kCGImagePropertyIPTCDictionary: [kCGImagePropertyIPTCCity: "Sydney"],
            kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: 33.8, kCGImagePropertyGPSLatitudeRef: "S",
                                            kCGImagePropertyGPSLongitude: 151.2, kCGImagePropertyGPSLongitudeRef: "E"]
        ] as [CFString: Any] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return try CopySource(fileURL: url, filename: "test", captureDate: Date())
    }

    private func inspect(_ data: Data) throws -> (type: String, properties: [CFString: Any]) {
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        let properties = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
        return (try XCTUnwrap(CGImageSourceGetType(source)) as String, properties)
    }

    private func centrePixel(of image: CGImage) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 4)
        let context = CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return Array(bytes.prefix(3))
    }
}
