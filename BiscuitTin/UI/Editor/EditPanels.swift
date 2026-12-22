import SwiftUI

/// Controls of the Crop tab (§13.5).
struct CropPanel: View {
    @ObservedObject var model: EditModel
    let onContentHeight: (CGFloat) -> Void
    /// While the dial is turned a grid helps to judge what is level.
    let onStraightening: (Bool) -> Void

    var body: some View {
        VStack(spacing: 12) {
            VStack(spacing: 0) {
                PanelValue(title: "Straighten", value: Self.degrees(model.recipe.straighten),
                           isChanged: model.recipe.straighten != 0)
                RulerSlider(title: "Straighten",
                            value: Binding(get: { model.recipe.straighten }, set: { model.setStraighten($0) }),
                            range: EditRecipe.straightenRange, tick: 1, pointsPerTick: 9, step: 0.1,
                            format: Self.degrees, onEditingChange: onStraightening)
            }
            HStack(spacing: 8) {
                button("Rotate left", "rotate.left") { model.rotate(clockwise: false) }
                button("Rotate right", "rotate.right") { model.rotate(clockwise: true) }
                button("Flip", "arrow.left.and.right.righttriangle.left.righttriangle.right") { model.flip() }
                Spacer()
                shapeMenu
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .modifier(PanelAvailability(model: model))
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onContentHeight($0) }
        .frame(maxHeight: .infinity)
    }

    private func button(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 19))
                .foregroundStyle(.white)
                .frame(width: 48, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
    }

    private var shapeMenu: some View {
        Menu {
            Picker("Shape", selection: Binding(get: { model.aspect }, set: { model.setAspect($0) })) {
                ForEach(CropAspect.allCases) { Text($0.title).tag($0) }
            }
            Picker("Direction", selection: Binding(get: { model.isPortrait }, set: { model.setPortrait($0) })) {
                Label("Landscape", systemImage: "rectangle").tag(false)
                Label("Portrait", systemImage: "rectangle.portrait").tag(true)
            }
            .disabled(model.aspect == .free || model.aspect == .square)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "aspectratio")
                Text(model.aspect.title)
                Image(systemName: "chevron.up.chevron.down").imageScale(.small)
            }
            .font(.subheadline)
            .frame(minHeight: 44)
        }
        .menuOrder(.fixed)
        .accessibilityLabel("Shape, \(model.aspect.title)")
    }

    static func degrees(_ value: Double) -> String {
        "\(value.formatted(.number.precision(.fractionLength(1)).sign(strategy: .always(includingZero: false))))°"
    }
}

/// Controls of the Adjust tab (§13.5): a row of tools that share one ruler.
struct AdjustPanel: View {
    @ObservedObject var model: EditModel
    let onContentHeight: (CGFloat) -> Void

    private var value: Int { model.recipe.adjustments[keyPath: model.tool.keyPath] }

    var body: some View {
        VStack(spacing: 12) {
            VStack(spacing: 0) {
                PanelValue(title: model.tool.title, value: Self.signed(Double(value)), isChanged: value != 0)
                RulerSlider(title: model.tool.title,
                            value: Binding(get: { Double(value) }, set: { model.setAdjustment(Int($0.rounded())) }),
                            range: Double(ColorAdjustments.range.lowerBound)...Double(ColorAdjustments.range.upperBound),
                            tick: 2, pointsPerTick: 7, step: 1, format: Self.signed)
                    // A new tool is a new ruler, not the old one sliding to another value.
                    .id(model.tool)
            }
            .padding(.horizontal, 20)

            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        toolButton("Auto", symbol: "wand.and.stars", isSelected: false,
                                   isChanged: model.isAutomatic) { model.toggleAutomatic() }
                            .accessibilityAddTraits(model.isAutomatic ? .isSelected : [])
                        ForEach(EditModel.Tool.allCases) { tool in
                            let value = model.recipe.adjustments[keyPath: tool.keyPath]
                            toolButton(tool.title, symbol: tool.symbol, isSelected: tool == model.tool,
                                       isChanged: value != 0) {
                                model.tool = tool
                                withAnimation { proxy.scrollTo(tool) }
                            }
                            .accessibilityValue(Self.signed(Double(value)))
                            .accessibilityAddTraits(tool == model.tool ? .isSelected : [])
                            .id(tool)
                        }
                    }
                    .padding(.horizontal, 12)
                }
                .scrollIndicators(.hidden)
            }
        }
        .padding(.vertical, 12)
        .modifier(PanelAvailability(model: model))
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { onContentHeight($0) }
        .frame(maxHeight: .infinity)
    }

    /// Yellow marks what differs from the original photo.
    private func toolButton(_ title: String, symbol: String, isSelected: Bool, isChanged: Bool,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 5) {
                Image(systemName: symbol)
                    .font(.system(size: 19))
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(.white.opacity(isSelected ? 0.22 : 0.08)))
                    .foregroundStyle(isChanged ? .yellow : .white)
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(isSelected ? .white : .secondary)
            }
            .frame(minWidth: 66)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }

    static func signed(_ value: Double) -> String {
        Int(value).formatted(.number.sign(strategy: .always(includingZero: false)))
    }
}

/// Nothing works until the photo has loaded, but that is usually too short to be worth showing.
/// Only a photo that can't be edited at all gets dimmed controls.
private struct PanelAvailability: ViewModifier {
    @ObservedObject var model: EditModel

    func body(content: Content) -> some View {
        content
            .allowsHitTesting(model.isLoaded)
            .disabled(model.errorMessage != nil)
            .opacity(model.errorMessage == nil ? 1 : 0.4)
    }
}

private struct PanelValue: View {
    let title: String
    let value: String
    let isChanged: Bool

    var body: some View {
        HStack(spacing: 6) {
            Text(title).foregroundStyle(.secondary)
            Text(value).monospacedDigit().foregroundStyle(isChanged ? .yellow : .white)
        }
        .font(.footnote.weight(.medium))
        .accessibilityHidden(true)
    }
}
