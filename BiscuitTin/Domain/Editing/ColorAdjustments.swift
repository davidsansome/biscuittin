import Foundation

/// Light and colour sliders, each −100…100 with 0 for no change (§13.5).
struct ColorAdjustments: Codable, Equatable, Sendable {
    var exposure = 0
    var highlights = 0
    var shadows = 0
    var contrast = 0
    var saturation = 0
    var warmth = 0
    var tint = 0

    static let range = -100...100
    /// Exposure at 100, in stops.
    private static let exposureStops = 2.0

    var isIdentity: Bool { self == ColorAdjustments() }

    /// The whole adjustment as one function of colour: gamma-encoded Display P3 in and out,
    /// 0…1. Evaluated into a lookup table by `EditRenderer`, so previews, saved photos and every
    /// frame of a Live Photo get the same result.
    func apply(_ red: Double, _ green: Double, _ blue: Double) -> (Double, Double, Double) {
        var r = red, g = green, b = blue

        if exposure != 0 || warmth != 0 || tint != 0 {
            r = Self.linear(r); g = Self.linear(g); b = Self.linear(b)
            if warmth != 0 || tint != 0 {
                let w = Double(warmth) / 100, t = Double(tint) / 100
                var gains = (pow(2, 0.4 * w + 0.1 * t), pow(2, -0.25 * t), pow(2, -0.5 * w + 0.1 * t))
                // Keep a neutral's brightness: only its colour should change.
                let level = Self.luma(gains.0, gains.1, gains.2)
                gains = (gains.0 / level, gains.1 / level, gains.2 / level)
                r *= gains.0; g *= gains.1; b *= gains.2
                (r, g, b) = Self.fit(r, g, b)
            }
            if exposure != 0 {
                let gain = pow(2, Double(exposure) / 100 * Self.exposureStops)
                // Brightening bends towards white rather than running past it, so bright areas
                // keep their detail.
                func expose(_ x: Double) -> Double { gain > 1 ? 1 - pow(1 - min(x, 1), gain) : x * gain }
                r = expose(r); g = expose(g); b = expose(b)
            }
            r = Self.encoded(r); g = Self.encoded(g); b = Self.encoded(b)
        }

        if contrast != 0 || highlights != 0 || shadows != 0 {
            let y = Self.luma(r, g, b)
            let scale = y > 0.0001 ? tone(y) / y : 1
            // Scaling all three together moves brightness without shifting hue.
            r *= scale; g *= scale; b *= scale
            (r, g, b) = Self.fit(r, g, b)
        }

        if saturation != 0 {
            let y = Self.luma(r, g, b)
            let amount = saturation > 0 ? 1 + Double(saturation) / 100 * 0.8 : 1 + Double(saturation) / 100
            (r, g, b) = Self.fit(y + (r - y) * amount, y + (g - y) * amount, y + (b - y) * amount)
        }
        return (min(max(r, 0), 1), min(max(g, 0), 1), min(max(b, 0), 1))
    }

    /// Contrast, highlights and shadows, as a curve on brightness. Always rising from 0 to 1
    /// except that lowering contrast lifts black and dims white.
    func tone(_ value: Double) -> Double {
        var y = value
        let s = Double(shadows) / 100 * 0.9, h = Double(highlights) / 100 * 0.9
        y += s * y * pow(1 - y, 3) + h * pow(y, 3) * (1 - y)
        let c = Double(contrast) / 100
        if c > 0 {
            y += c * 0.65 * (y * y * (3 - 2 * y) - y)
        } else if c < 0 {
            y += -c * 0.4 * (0.5 - y)
        }
        return min(max(y, 0), 1)
    }

    // MARK: - Colour helpers (Display P3 primaries, sRGB curve)

    static func luma(_ r: Double, _ g: Double, _ b: Double) -> Double { 0.229 * r + 0.6917 * g + 0.0793 * b }

    static func linear(_ v: Double) -> Double { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
    static func encoded(_ v: Double) -> Double { v <= 0.0031308 ? v * 12.92 : 1.055 * pow(v, 1 / 2.4) - 0.055 }

    /// Brings an out-of-range colour back by fading it towards the grey of the same brightness.
    /// Clipping each channel on its own would change the hue.
    private static func fit(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
        let y = min(max(luma(r, g, b), 0), 1)
        let top = max(r, g, b), bottom = min(r, g, b)
        var keep = 1.0
        if top > 1 { keep = min(keep, (1 - y) / max(top - y, 0.0001)) }
        if bottom < 0 { keep = min(keep, y / max(y - bottom, 0.0001)) }
        guard keep < 1 else { return (r, g, b) }
        return (y + (r - y) * keep, y + (g - y) * keep, y + (b - y) * keep)
    }

    // MARK: - Auto

    /// Slider positions suggested by a photo's brightness. Moves the ordinary sliders, so what
    /// Auto did is visible and each part can be changed.
    ///
    /// - Parameter lumas: gamma-encoded brightness of a sample of pixels, 0…1.
    static func automatic(for lumas: [Double]) -> ColorAdjustments {
        guard !lumas.isEmpty else { return ColorAdjustments() }
        let sorted = lumas.sorted()
        func percentile(_ p: Double) -> Double { sorted[Int(p * Double(sorted.count - 1))] }
        func share(_ matches: (Double) -> Bool) -> Double { Double(lumas.filter(matches).count) / Double(lumas.count) }
        func clamp(_ value: Double, _ range: ClosedRange<Double>) -> Int {
            Int(min(max(value, range.lowerBound), range.upperBound).rounded())
        }

        var result = ColorAdjustments()
        // Halfway to a mid-grey median: night and snow scenes are meant to be dark and bright.
        let stops = log2(linear(0.47) / max(linear(percentile(0.5)), 0.002))
        result.exposure = clamp(stops / exposureStops * 50, -20...32)
        result.contrast = clamp((0.92 - (percentile(0.99) - percentile(0.01))) * 80, 0...30)
        result.shadows = clamp(share { $0 < 0.15 } * 70, 0...35)
        result.highlights = clamp(-share { $0 > 0.92 } * 100, -40...0)
        result.saturation = 8
        return result
    }
}
