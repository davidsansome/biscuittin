import SwiftUI

/// A ruler that slides under a fixed pointer. Allows finer control than a slider, because the
/// finger can start anywhere and the ruler can be longer than the screen.
struct RulerSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    /// Between two ticks. Every tenth tick is longer.
    let tick: Double
    let pointsPerTick: CGFloat
    /// The precision of `value`.
    let step: Double
    let format: (Double) -> String
    var onEditingChange: (Bool) -> Void = { _ in }

    @State private var start: Double?
    @GestureState private var isDragging = false

    var body: some View {
        Canvas { context, size in draw(in: &context, size: size) }
            .frame(height: 40)
            .mask {
                LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.2),
                                       .init(color: .black, location: 0.8), .init(color: .clear, location: 1)],
                               startPoint: .leading, endPoint: .trailing)
            }
            .contentShape(Rectangle())
            .gesture(drag)
            .simultaneousGesture(TapGesture(count: 2).onEnded { withAnimation { value = 0 } })
            .onChange(of: isDragging) { _, dragging in
                if !dragging { start = nil }
                onEditingChange(dragging)
            }
            .sensoryFeedback(.selection, trigger: Int((value / tick).rounded()))
            .accessibilityElement()
            .accessibilityLabel(title)
            .accessibilityValue(format(value))
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: set(value + tick)
                case .decrement: set(value - tick)
                @unknown default: break
                }
            }
            .accessibilityAction(named: "Reset") { value = 0 }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 2)
            .updating($isDragging) { _, state, _ in state = true }
            .onChanged { gesture in
                let from = start ?? value
                if start == nil { start = from }
                var next = from - Double(gesture.translation.width / pointsPerTick) * tick
                // Zero is easy to come back to.
                if abs(next) < tick * 0.6 { next = 0 }
                set(next)
            }
    }

    private func set(_ next: Double) {
        let limited = min(max(next, range.lowerBound), range.upperBound)
        let stepped = (limited / step).rounded() * step
        if stepped != value { value = stepped }
    }

    private func draw(in context: inout GraphicsContext, size: CGSize) {
        let middle = size.width / 2
        let base = size.height - 4
        func x(_ v: Double) -> CGFloat { middle + CGFloat((v - value) / tick) * pointsPerTick }

        for index in Int((range.lowerBound / tick).rounded())...Int((range.upperBound / tick).rounded()) {
            let position = x(Double(index) * tick)
            guard position > -2, position < size.width + 2 else { continue }
            let isMajor = index % 10 == 0
            let height: CGFloat = isMajor ? 14 : 8
            context.fill(Path(CGRect(x: position - 0.5, y: base - height, width: 1, height: height)),
                         with: .color(.white.opacity(isMajor ? 0.9 : 0.45)))
        }
        // Where "no change" is, and how far the value is from it.
        context.fill(Path(ellipseIn: CGRect(x: x(0) - 2.5, y: base - 24, width: 5, height: 5)),
                     with: .color(.white))
        context.fill(Path(CGRect(x: middle - 1, y: base - 28, width: 2, height: 28)), with: .color(.yellow))
    }
}
