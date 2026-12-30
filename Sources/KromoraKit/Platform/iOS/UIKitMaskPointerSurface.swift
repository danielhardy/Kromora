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
        /// The finger or Pencil that owns the stroke in flight.
        private var activeTouch: UITouch?
        /// Fingers that may navigate, in landing order. A finger that was down when a Pencil took
        /// over, or that landed during a Pencil stroke, is a resting hand and never joins.
        private var fingers: [UITouch] = []
        private var navigation: NavigationSample?
        private var isPinching = false

        private struct NavigationSample {
            let touches: [ObjectIdentifier]
            let center: CGPoint
            let distance: CGFloat
        }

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
            if activeTouch?.type == .pencil { return }
            if let pencil = touches.first(where: { $0.type == .pencil }) {
                cancelStroke(event)
                fingers = []
                navigation = nil
                endPinch(at: pencil.location(in: self), event)
                beginStroke(pencil, event)
                return
            }
            fingers.append(contentsOf: touches)
            if fingers.count >= 2 {
                cancelStroke(event)
            } else if policy.draws(isPencil: false), activeTouch == nil, let finger = fingers.first
            {
                beginStroke(finger, event)
                return
            }
            navigate(event)
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            guard let activeTouch else {
                if fingers.contains(where: touches.contains) { navigate(event) }
                return
            }
            guard touches.contains(activeTouch) else { return }
            send(.dragged(samples(for: activeTouch, in: event, includePredicted: true)), event)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            removeFingers(touches, event)
            guard let activeTouch, touches.contains(activeTouch) else { return }
            self.activeTouch = nil
            // `.ended` carries one sample, so anything coalesced before it goes out as a drag first.
            let actual = samples(for: activeTouch, in: event, includePredicted: false)
            if actual.count > 1 { send(.dragged(Array(actual.dropLast())), event) }
            send(.ended(actual.last), event)
            // A lifted finger hovers over nothing, so no handle stays highlighted.
            send(.exited, event)
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            removeFingers(touches, event)
            guard let activeTouch, touches.contains(activeTouch) else { return }
            cancelStroke(event)
        }

        private func beginStroke(_ touch: UITouch, _ event: UIEvent?) {
            activeTouch = touch
            send(.began(samples(for: touch, in: event, includePredicted: true)), event)
        }

        private func cancelStroke(_ event: UIEvent?) {
            guard activeTouch != nil else { return }
            activeTouch = nil
            send(.cancelled, event)
            send(.exited, event)
        }

        private func removeFingers(_ touches: Set<UITouch>, _ event: UIEvent?) {
            guard fingers.contains(where: touches.contains) else { return }
            let center = navigation?.center
            fingers.removeAll(where: touches.contains)
            if fingers.count < 2, let center { endPinch(at: center, event) }
            // Take a new baseline from the fingers that stay, so the canvas does not jump.
            if activeTouch == nil { navigate(event) }
        }

        private func endPinch(at point: CGPoint, _ event: UIEvent?) {
            guard isPinching else { return }
            isPinching = false
            send(.magnified(MaskNativeMagnification(point: point, factor: 1, phase: .ended)), event)
        }

        /// Two fingers pan and zoom. One finger pans only when fingers are not allowed to draw.
        /// Movement is reported only against a baseline from the same touches.
        private func navigate(_ event: UIEvent?) {
            let pair = Array(fingers.prefix(2))
            guard pair.count == 2 || (pair.count == 1 && !policy.draws(isPencil: false)) else {
                navigation = nil
                return
            }
            let first = pair[0].location(in: self)
            let last = pair[pair.count - 1].location(in: self)
            let current = NavigationSample(
                touches: pair.map(ObjectIdentifier.init),
                center: CGPoint(x: (first.x + last.x) / 2, y: (first.y + last.y) / 2),
                distance: hypot(last.x - first.x, last.y - first.y))
            let previous = navigation.flatMap { $0.touches == current.touches ? $0 : nil }
            navigation = current
            if pair.count == 2, !isPinching {
                isPinching = true
                send(
                    .magnified(
                        MaskNativeMagnification(point: current.center, factor: 1, phase: .began)),
                    event)
            }
            guard let previous else { return }
            let delta = CGSize(
                width: current.center.x - previous.center.x,
                height: current.center.y - previous.center.y)
            if delta != .zero {
                send(
                    .translated(MaskNativeTranslation(point: current.center, delta: delta)), event)
            }
            guard previous.distance > 0, current.distance != previous.distance else { return }
            send(
                .magnified(
                    MaskNativeMagnification(
                        point: current.center,
                        factor: Double(current.distance / previous.distance), phase: .changed)),
                event)
        }

        /// Modifiers come from the touch event itself; this view is never first responder, so it
        /// receives no key presses. Like the Mac surface, a non-interactive surface stays quiet.
        private func send(_ pointer: MaskNativePointerEvent, _ event: UIEvent?) {
            guard isInteractive else { return }
            onPointer?(pointer, EventModifiers(event?.modifierFlags ?? []))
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
