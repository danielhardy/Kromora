#if os(iOS)
    import SwiftUI
    import UIKit

    /// UIKit owns high-frequency touch delivery while SwiftUI owns canvas presentation.
    struct MaskPointerSurface: UIViewRepresentable {
        let isInteractive: Bool
        let policy: MobileDrawingPolicy
        let onPointer: (MaskNativePointerEvent, EventModifiers) -> Void

        func makeUIView(context: Context) -> MaskPointerUIView {
            let view = MaskPointerUIView()
            view.policy = policy
            view.onPointer = onPointer
            view.isInteractive = isInteractive
            return view
        }

        func updateUIView(_ view: MaskPointerUIView, context: Context) {
            view.policy = policy
            view.onPointer = onPointer
            view.isInteractive = isInteractive
        }
    }

    @MainActor
    final class MaskPointerUIView: UIView {
        var policy: MobileDrawingPolicy = .fingerAndPencil
        var onPointer: ((MaskNativePointerEvent, EventModifiers) -> Void)?
        var isInteractive = false
        private var activeTouch: UITouch?

        override init(frame: CGRect) {
            super.init(frame: frame)
            isMultipleTouchEnabled = true
            backgroundColor = .clear
            isOpaque = false
            accessibilityElementsHidden = true
        }

        required init?(coder: NSCoder) { nil }

        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
            isInteractive && super.point(inside: point, with: event)
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard activeTouch == nil, let touch = drawingTouch(in: touches) else { return }
            activeTouch = touch
            send(.began(samples(for: touch, in: event, includePredicted: true)), event)
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let activeTouch, touches.contains(activeTouch) else { return }
            send(.dragged(samples(for: activeTouch, in: event, includePredicted: true)), event)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let activeTouch, touches.contains(activeTouch) else { return }
            self.activeTouch = nil
            // `.ended` carries one sample, so anything coalesced before it goes out as a drag first.
            let actual = samples(for: activeTouch, in: event, includePredicted: false)
            if actual.count > 1 { send(.dragged(Array(actual.dropLast())), event) }
            send(.ended(actual.last), event)
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let activeTouch, touches.contains(activeTouch) else { return }
            self.activeTouch = nil
            send(.cancelled, event)
        }

        /// Modifiers come from the touch event itself; this view is never first responder, so it
        /// receives no key presses. Like the Mac surface, a non-interactive surface stays quiet.
        private func send(_ pointer: MaskNativePointerEvent, _ event: UIEvent?) {
            guard isInteractive else { return }
            onPointer?(pointer, EventModifiers(event?.modifierFlags ?? []))
        }

        private func drawingTouch(in touches: Set<UITouch>) -> UITouch? {
            touches.first { touch in
                let pencil = touch.type == .pencil
                return policy.draws(isPencil: pencil)
            }
        }

        private func samples(
            for touch: UITouch, in event: UIEvent?, includePredicted: Bool
        ) -> [MaskNativePointerSample] {
            let actual = samples(event?.coalescedTouches(for: touch) ?? [touch])
            guard includePredicted else { return actual }
            return actual + samples(event?.predictedTouches(for: touch) ?? [], predicted: true)
        }

        private func samples(
            _ touches: [UITouch], predicted: Bool = false
        ) -> [MaskNativePointerSample] {
            touches.map { touch in
                let pressure =
                    touch.type == .pencil && touch.maximumPossibleForce > 0
                    ? Double(touch.force / touch.maximumPossibleForce) : nil
                return MaskNativePointerSample(
                    point: touch.location(in: self), pressure: pressure,
                    time: touch.timestamp, isPredicted: predicted)
            }
        }
    }
#endif
