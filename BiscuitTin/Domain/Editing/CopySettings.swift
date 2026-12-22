import CoreGraphics
import Foundation
import UniformTypeIdentifiers

/// File formats a resized copy can be written in (§13.5).
enum CopyFormat: String, Codable, CaseIterable, Identifiable {
    case jpeg, heic, png

    var id: String { rawValue }

    var title: String {
        switch self {
        case .jpeg: "JPEG"
        case .heic: "HEIC"
        case .png: "PNG"
        }
    }

    var type: UTType {
        switch self {
        case .jpeg: .jpeg
        case .heic: .heic
        case .png: .png
        }
    }

    var fileExtension: String {
        switch self {
        case .jpeg: "jpg"
        case .heic: "heic"
        case .png: "png"
        }
    }

    /// ImageIO offers one quality value for both lossy formats, and nothing for PNG.
    var hasQuality: Bool { self != .png }
}

/// What the user has asked a resized copy to be (§13.5).
struct CopySettings: Codable, Equatable {
    static let qualityRange = 10...100
    static let minimumLongEdge = 16

    /// Longest side in pixels. A copy is never enlarged past its source, so this can exceed it.
    var longEdge = 2048
    var format = CopyFormat.jpeg
    /// Kept apart because the two encoders' scales are not equivalent.
    var jpegQuality = 80
    var heicQuality = 80
    /// When set, quality is chosen automatically and `longEdge` is only an upper bound.
    var byteLimit: Int?
    var removesLocation = true

    /// Leaves out `removesLocation`: it is a privacy default, so turning it off is a decision
    /// about one photo and is not remembered for the next.
    private enum CodingKeys: String, CodingKey {
        case longEdge, format, jpegQuality, heicQuality, byteLimit
    }

    var quality: Int {
        get { format == .heic ? heicQuality : jpegQuality }
        set {
            let value = min(max(newValue, Self.qualityRange.lowerBound), Self.qualityRange.upperBound)
            switch format {
            case .jpeg: jpegQuality = value
            case .heic: heicQuality = value
            case .png: break
            }
        }
    }
}

/// Size arithmetic for resized copies. Pure, so it can be tested without images.
enum CopySize {
    private static let commonLongEdges = [640, 1024, 1280, 1600, 1920, 2048, 2560, 3200, 4096]

    /// The size of a copy whose longest side is `longEdge`, never larger than `source`.
    static func fitting(_ source: CGSize, longEdge: Int) -> CGSize {
        let sourceLongEdge = max(source.width, source.height)
        guard sourceLongEdge > 0 else { return .zero }
        let scale = min(1, CGFloat(longEdge) / sourceLongEdge)
        return CGSize(width: max(1, (source.width * scale).rounded()),
                      height: max(1, (source.height * scale).rounded()))
    }

    /// Stops for the size slider: the common sizes below the source, the source itself, and
    /// `current` when it is a size the user typed.
    static func stops(for source: CGSize, including current: Int) -> [Int] {
        let sourceLongEdge = Int(max(source.width, source.height))
        guard sourceLongEdge > 0 else { return [] }
        var stops = Set(commonLongEdges.filter { $0 < sourceLongEdge })
        stops.insert(sourceLongEdge)
        stops.insert(min(current, sourceLongEdge))
        return stops.sorted()
    }

    /// Longest side of the largest copy that fits inside the typed sides, or nil when neither
    /// is usable. With one side, the other follows the photo's shape.
    static func longEdge(fittingWidth width: Int?, height: Int?, source: CGSize) -> Int? {
        guard source.width > 0, source.height > 0 else { return nil }
        let scales = [width.map { CGFloat($0) / source.width },
                      height.map { CGFloat($0) / source.height }]
            .compactMap { $0 }
            .filter { $0 > 0 }
        guard let scale = scales.min() else { return nil }
        let sourceLongEdge = max(source.width, source.height)
        let edge = Int((sourceLongEdge * min(1, scale)).rounded())
        return max(edge, min(CopySettings.minimumLongEdge, Int(sourceLongEdge)))
    }
}

/// Finds the best encoding that fits a file size limit (§13.5).
enum CopyLimitSearch {
    /// Below this, compression damage is more visible than the loss of detail from making the
    /// image smaller, so the search gives up pixels instead.
    static let qualityFloor = 40
    static let qualityCeiling = 95
    private static let maxShrinks = 12

    struct Attempt {
        let data: Data
        let longEdge: Int
        let quality: Int
    }

    /// Keeps `longEdge` and takes the highest quality that fits. Only if the floor quality is
    /// still too big does it shrink the image, by as much as the overshoot suggests.
    ///
    /// Returns the smallest attempt when nothing fits; callers compare its size to the limit.
    static func best(byteLimit: Int,
                     longEdge: Int,
                     hasQuality: Bool,
                     encode: (_ longEdge: Int, _ quality: Int) throws -> Data) throws -> Attempt {
        var edge = longEdge
        let floor = hasQuality ? qualityFloor : 100
        var smallest = Attempt(data: try encode(edge, floor), longEdge: edge, quality: floor)

        for _ in 0..<maxShrinks where smallest.data.count > byteLimit {
            guard edge > CopySettings.minimumLongEdge else { break }
            // File size goes roughly with pixel count, the square of the edge. The margin makes
            // the next attempt likely to fit, and the cap keeps every step moving.
            let ratio = (Double(byteLimit) / Double(smallest.data.count)).squareRoot() * 0.97
            edge = max(CopySettings.minimumLongEdge, Int(Double(edge) * min(ratio, 0.95)))
            smallest = Attempt(data: try encode(edge, floor), longEdge: edge, quality: floor)
        }

        guard hasQuality, smallest.data.count <= byteLimit else { return smallest }

        var best = smallest
        var low = floor + 1
        var high = qualityCeiling
        while low <= high {
            let middle = (low + high) / 2
            let data = try encode(edge, middle)
            if data.count <= byteLimit {
                best = Attempt(data: data, longEdge: edge, quality: middle)
                low = middle + 1
            } else {
                high = middle - 1
            }
        }
        return best
    }
}
