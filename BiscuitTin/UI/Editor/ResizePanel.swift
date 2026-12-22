import SwiftUI

/// Controls of the Resize tab (§13.5). Every row is always present, so nothing moves when the
/// photo finishes loading or the format changes.
struct ResizePanel: View {
    @ObservedObject var model: ResizeModel
    /// Reports the height the controls need, so the photo gets everything they don't.
    let onContentHeight: (CGFloat) -> Void
    let onEnterSize: () -> Void
    let onEnterLimit: () -> Void

    private static let limitPresets = [500_000, 1_000_000, 2_000_000, 5_000_000, 10_000_000]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                summary
                sizeControl
                Picker("Format", selection: $model.settings.format) {
                    ForEach(CopyFormat.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                qualityControl
                limitControl
                locationControl
            }
            .font(.subheadline)
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onContentHeight($0) }
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    // MARK: - Rows

    private var summary: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(model.copy.map { Self.bytes($0.data.count) } ?? "–")
                    .font(.title2.weight(.semibold))
                    .monospacedDigit()
                Spacer()
                ProgressView().opacity(model.isRendering ? 1 : 0)
            }
            summaryDetail.lineLimit(1).minimumScaleFactor(0.8)
        }
        .accessibilityElement(children: .combine)
    }

    private var summaryDetail: Text {
        if let message = model.errorMessage {
            return Text(message).foregroundStyle(.red)
        }
        if let copy = model.copy, !copy.fitsLimit, let limit = model.settings.byteLimit {
            return Text("Can’t get under \(Self.bytes(limit)) as \(copy.format.title)").foregroundStyle(.orange)
        }
        // While a render is running the two sizes can differ without any limit being involved.
        if model.settings.byteLimit != nil, !model.isRendering,
           let size = model.copy?.pixelSize, size != model.requestedSize {
            return Text("Reduced to \(Self.dimensions(size)) to fit").foregroundStyle(.secondary)
        }
        let original = Self.dimensions(model.source?.pixelSize ?? model.sourceSize)
        let detail = model.source.map { "Original: \(Self.bytes($0.byteCount)), \(original)" }
        return Text(detail ?? "Original: \(original)").foregroundStyle(.secondary)
    }

    private var sizeControl: some View {
        let stops = CopySize.stops(for: model.sourceSize, including: model.settings.longEdge)
        return VStack(spacing: 4) {
            HStack {
                Text(model.settings.byteLimit == nil ? "Size" : "Largest size")
                Spacer()
                Button(Self.dimensions(model.requestedSize), action: onEnterSize)
                    .monospacedDigit()
                    .accessibilityHint("Enter an exact width or height")
            }
            if stops.count > 1 {
                Slider(value: stopBinding(stops), in: 0...Double(stops.count - 1), step: 1) { Text("Size") }
                    .accessibilityValue(Self.dimensions(model.requestedSize))
            }
        }
    }

    private var qualityControl: some View {
        let isAutomatic = model.settings.byteLimit != nil
        let hasQuality = model.settings.format.hasQuality
        // With a limit the slider shows the quality that was found.
        let shown = isAutomatic ? (model.copy?.quality ?? model.settings.quality) : model.settings.quality
        return VStack(spacing: 4) {
            HStack {
                Text("Quality")
                Spacer()
                Text(!hasQuality ? "Lossless"
                     : !isAutomatic ? "\(shown)"
                     : model.copy == nil ? "Automatic" : "Automatic, \(shown)")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { hasQuality ? Double(shown) : 100 },
                                  set: { model.settings.quality = Int($0.rounded()) }),
                   in: Double(CopySettings.qualityRange.lowerBound)...Double(CopySettings.qualityRange.upperBound)) {
                Text("Quality")
            }
            .disabled(!hasQuality || isAutomatic)
        }
    }

    private var limitControl: some View {
        HStack {
            Text("Keep file under")
            Spacer()
            Menu {
                Button("No limit") { model.settings.byteLimit = nil }
                ForEach(Self.limitPresets, id: \.self) { limit in
                    Button(Self.bytes(limit)) { model.settings.byteLimit = limit }
                }
                Button("Other…", action: onEnterLimit)
            } label: {
                HStack(spacing: 4) {
                    Text(model.settings.byteLimit.map(Self.bytes) ?? "No limit")
                    Image(systemName: "chevron.up.chevron.down").imageScale(.small)
                }
            }
            .menuOrder(.fixed)
        }
    }

    private var locationControl: some View {
        let hasNone = model.source.map { !$0.hasLocation } ?? false
        return Toggle(isOn: $model.settings.removesLocation) {
            Text(hasNone ? "Remove location (none in this photo)" : "Remove location")
                .foregroundStyle(hasNone ? .secondary : .primary)
        }
        .disabled(hasNone)
    }

    // MARK: - Input

    private func stopBinding(_ stops: [Int]) -> Binding<Double> {
        let current = min(model.settings.longEdge, stops.last ?? 0)
        return Binding(
            get: { Double(stops.firstIndex(of: current) ?? stops.count - 1) },
            set: { value in
                let index = min(max(Int(value.rounded()), 0), stops.count - 1)
                guard stops[index] != current else { return }
                model.settings.longEdge = stops[index]
            })
    }

    // MARK: - Formatting

    private static func dimensions(_ size: CGSize) -> String {
        "\(Int(size.width)) × \(Int(size.height))"
    }

    /// Decimal units, like Files. Where a website means 1,048,576 bytes by "1 MB", a copy
    /// kept under 1,000,000 fits that too.
    static func bytes(_ count: Int) -> String {
        guard count >= 1_000_000 else { return count.formatted(.byteCount(style: .file)) }
        // The system style rounds 1.04 MB to "1 MB", which hides whether a copy fits.
        let megabytes = (Double(count) / 1_000_000)
            .formatted(.number.precision(.fractionLength(0...2)).rounded(rule: .up))
        return "\(megabytes) MB"
    }
}
