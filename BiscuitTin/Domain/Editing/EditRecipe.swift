import CoreGraphics
import Foundation

/// Everything the Edit screen can do to a photo, as instructions rather than pixels (§13.5).
///
/// Applied in this order: colour, flip, quarter turns, straighten, crop. Saved with the photo, so
/// reopening Edit shows the same crop and slider positions, still working from the original.
struct EditRecipe: Codable, Equatable, Sendable {
    /// Mirrored left to right, before turning.
    var isFlipped = false
    /// Clockwise, 0–3.
    var quarterTurns = 0
    /// Clockwise degrees, on top of the quarter turns.
    var straighten = 0.0
    var crop = CropArea.full
    var adjustments = ColorAdjustments()

    static let straightenRange = -45.0...45.0

    var isIdentity: Bool { !changesGeometry && adjustments.isIdentity }
    var changesGeometry: Bool {
        isFlipped || quarterTurns != 0 || straighten != 0 || crop != .full
    }

    mutating func resetGeometry() {
        self = EditRecipe(adjustments: adjustments)
    }

    /// Turns what is on screen, crop included, by 90°.
    mutating func rotate(clockwise: Bool) {
        quarterTurns = (quarterTurns + (clockwise ? 1 : 3)) % 4
        crop = clockwise
            ? CropArea(centerX: 1 - crop.centerY, centerY: crop.centerX, width: crop.height, height: crop.width)
            : CropArea(centerX: crop.centerY, centerY: 1 - crop.centerX, width: crop.height, height: crop.width)
    }

    /// Mirrors what is on screen left to right. The stored flip comes before the turns, and a
    /// mirror reverses every rotation it is moved past.
    mutating func flip() {
        isFlipped.toggle()
        quarterTurns = (4 - quarterTurns) % 4
        straighten = straighten == 0 ? 0 : -straighten
        crop.centerX = 1 - crop.centerX
    }

    // MARK: - Geometry

    /// The photo's size after the quarter turns; what `crop` is a fraction of.
    func turnedSize(of source: CGSize) -> CGSize {
        quarterTurns % 2 == 0 ? source : CGSize(width: source.height, height: source.width)
    }

    func outputSize(for source: CGSize) -> CGSize { geometry(for: source).size }

    /// Maps source pixels to output pixels, both with the origin at the top left.
    func geometry(for source: CGSize) -> (transform: CGAffineTransform, size: CGSize) {
        var transform = CGAffineTransform.identity
        if isFlipped {
            transform = transform.concatenating(CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: source.width, ty: 0))
        }
        var size = source
        for _ in 0..<quarterTurns {
            // (x, y) → (height − y, x)
            transform = transform.concatenating(CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: size.height, ty: 0))
            size = CGSize(width: size.height, height: size.width)
        }

        let output = CGSize(width: max(1, (crop.width * size.width).rounded()),
                            height: max(1, (crop.height * size.height).rounded()))
        let center = CGPoint(x: crop.centerX * size.width, y: crop.centerY * size.height)
        guard straighten != 0 else {
            // Whole pixels, so an unstraightened crop copies them exactly instead of blending.
            let x = min(max(0, (center.x - output.width / 2).rounded()), size.width - output.width)
            let y = min(max(0, (center.y - output.height / 2).rounded()), size.height - output.height)
            return (transform.concatenating(CGAffineTransform(translationX: -x, y: -y)), output)
        }
        transform = transform
            .concatenating(CGAffineTransform(translationX: -center.x, y: -center.y))
            .concatenating(CGAffineTransform(rotationAngle: straighten * .pi / 180))
            .concatenating(CGAffineTransform(translationX: output.width / 2, y: output.height / 2))
        return (transform, output)
    }
}

/// The kept part of a photo, as fractions of its turned size. The centre is a point of the photo
/// and the sides are level on screen, so straightening turns the photo about the crop's centre.
struct CropArea: Codable, Equatable, Sendable {
    var centerX: Double
    var centerY: Double
    var width: Double
    var height: Double

    static let full = CropArea(centerX: 0.5, centerY: 0.5, width: 1, height: 1)

    /// Half the size of the smallest box, level with the *photo*, that holds the tilted crop.
    private func halfReach(angle: Double, in size: CGSize) -> CGSize {
        let radians = abs(angle) * .pi / 180
        let w = width * size.width, h = height * size.height
        return CGSize(width: (w * cos(radians) + h * sin(radians)) / 2,
                      height: (w * sin(radians) + h * cos(radians)) / 2)
    }

    /// Whether every corner is inside the photo, so that no blank area shows.
    func fits(angle: Double, in size: CGSize) -> Bool {
        let reach = halfReach(angle: angle, in: size)
        let slack = 0.01
        let x = centerX * size.width, y = centerY * size.height
        return x - reach.width >= -slack && x + reach.width <= size.width + slack
            && y - reach.height >= -slack && y + reach.height <= size.height + slack
    }

    /// This crop shrunk, keeping its shape, and then moved, by as little as makes it fit.
    func constrained(angle: Double, in size: CGSize) -> CropArea {
        var result = self
        var reach = halfReach(angle: angle, in: size)
        let scale = min(1, size.width / (2 * reach.width), size.height / (2 * reach.height))
        if scale < 1 {
            result.width *= scale
            result.height *= scale
            reach = CGSize(width: reach.width * scale, height: reach.height * scale)
        }
        let marginX = min(0.5, reach.width / size.width), marginY = min(0.5, reach.height / size.height)
        result.centerX = min(max(centerX, marginX), 1 - marginX)
        result.centerY = min(max(centerY, marginY), 1 - marginY)
        return result
    }

    /// Moves from this crop, which fits, towards `target` as far as still fits. The two axes are
    /// then tried separately, so a drag past one edge keeps following the finger along it.
    ///
    /// - Parameter keepingShape: skips that second step, which would change a locked shape.
    func limited(towards target: CropArea, keepingShape: Bool, angle: Double, in size: CGSize) -> CropArea {
        func furthest(from start: CropArea, to end: CropArea) -> CropArea {
            if end.fits(angle: angle, in: size) { return end }
            // The crops that fit form a convex set, so there is one crossing to search for.
            var low = 0.0, high = 1.0
            for _ in 0..<24 {
                let middle = (low + high) / 2
                if start.mixed(with: end, middle).fits(angle: angle, in: size) { low = middle } else { high = middle }
            }
            return start.mixed(with: end, low)
        }
        var result = furthest(from: self, to: target)
        guard result != target, !keepingShape else { return result }
        var sideways = result
        sideways.centerX = target.centerX
        sideways.width = target.width
        result = furthest(from: result, to: sideways)
        var upright = result
        upright.centerY = target.centerY
        upright.height = target.height
        return furthest(from: result, to: upright)
    }

    private func mixed(with other: CropArea, _ t: Double) -> CropArea {
        CropArea(centerX: centerX + (other.centerX - centerX) * t,
                 centerY: centerY + (other.centerY - centerY) * t,
                 width: width + (other.width - width) * t,
                 height: height + (other.height - height) * t)
    }

    /// About the same area in a new shape (width ÷ height, in pixels).
    func reshaped(to ratio: Double, angle: Double, in size: CGSize) -> CropArea {
        let area = width * size.width * height * size.height
        var result = self
        result.width = (area * ratio).squareRoot() / size.width
        result.height = (area / ratio).squareRoot() / size.height
        return result.constrained(angle: angle, in: size)
    }

    func ratio(in size: CGSize) -> Double { (width * size.width) / (height * size.height) }
}

/// Shapes offered for the crop.
enum CropAspect: String, CaseIterable, Identifiable {
    case free, original, square, fourThree, threeTwo, sixteenNine

    var id: String { rawValue }

    var title: String {
        switch self {
        case .free: "Free"
        case .original: "Original"
        case .square: "Square"
        case .fourThree: "4:3"
        case .threeTwo: "3:2"
        case .sixteenNine: "16:9"
        }
    }

    /// Width ÷ height, or nil for a free crop.
    func ratio(turnedSize: CGSize, portrait: Bool) -> Double? {
        let landscape: Double
        switch self {
        case .free: return nil
        case .original:
            let ratio = turnedSize.width / turnedSize.height
            landscape = max(ratio, 1 / ratio)
        case .square: return 1
        case .fourThree: landscape = 4.0 / 3
        case .threeTwo: landscape = 3.0 / 2
        case .sixteenNine: landscape = 16.0 / 9
        }
        return portrait ? 1 / landscape : landscape
    }
}

/// How a recipe is stored in PhotoKit's adjustment data.
struct SavedEdit: Codable, Equatable {
    static let formatIdentifier = "dev.biscuittin.edit"
    static let formatVersion = "1"

    var recipe: EditRecipe
    /// False when the edit was made on top of one this app cannot replay: another app's, or a
    /// rotation from before recipes existed. PhotoKit keeps only the first original and the
    /// latest result, so such a recipe can never be applied again and must not be reopened.
    var startsFromOriginal: Bool

    static func decode(formatIdentifier: String, formatVersion: String, data: Data) -> SavedEdit? {
        guard formatIdentifier == Self.formatIdentifier, formatVersion == Self.formatVersion else { return nil }
        return try? JSONDecoder().decode(SavedEdit.self, from: data)
    }
}
