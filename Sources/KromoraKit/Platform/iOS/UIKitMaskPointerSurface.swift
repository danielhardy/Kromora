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
        private var navigationTouches: [ObjectIdentifier: UITouch] = [:]
        private var lastNavigationCenter: CGPoint?
        private var lastNavigationDistance: CGFloat?
        private var singleNavigationTouch: UITouch?
        private var lastSingleNavigationPoint: CGPoint?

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
            for touch in touches { navigationTouches[ObjectIdentifier(touch)] = touch }
            if let singleNavigationTouch,
                let pencil = touches.first(where: { $0.type == .pencil })
            {
                navigationTouches.removeValue(forKey: ObjectIdentifier(singleNavigationTouch))
                self.singleNavigationTouch = nil
                lastSingleNavigationPoint = nil
                activeTouch = pencil
                send(.began(samples(for: pencil, in: event, includePredicted: true)), event)
                return
            }
            if activeTouch?.type == .pencil { return }
            if policy == .pencilOnly, let finger = touches.first(where: { $0.type != .pencil }) {
                if let singleNavigationTouch, singleNavigationTouch !== finger {
                    self.singleNavigationTouch = nil
                    lastSingleNavigationPoint = nil
                    updateNavigation(event)
                    return
                }
                singleNavigationTouch = finger
                lastSingleNavigationPoint = finger.location(in: self)
                return
            }
            if let activeTouch, activeTouch.type != .pencil,
                let pencil = touches.first(where: { $0.type == .pencil })
            {
                self.activeTouch = nil
                send(.cancelled, event)
                self.activeTouch = pencil
                send(.began(samples(for: pencil, in: event, includePredicted: true)), event)
                return
            }
            if navigationTouches.count >= 2 {
                if let activeTouch, activeTouch.type != .pencil {
                    self.activeTouch = nil
                    send(.cancelled, event)
                }
                updateNavigation(event)
                return
            }
            guard activeTouch == nil, let touch = drawingTouch(in: touches) else { return }
            activeTouch = touch
            send(.began(samples(for: touch, in: event, includePredicted: true)), event)
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            if let singleNavigationTouch, touches.contains(singleNavigationTouch) {
                let point = singleNavigationTouch.location(in: self)
                if let previous = lastSingleNavigationPoint {
                    send(
                        .translated(
                            MaskNativeTranslation(
                                point: point,
                                delta: CGSize(
                                    width: point.x - previous.x, height: point.y - previous.y))),
                        event)
                }
                lastSingleNavigationPoint = point
                return
            }
            if navigationTouches.count >= 2, activeTouch?.type != .pencil {
                updateNavigation(event)
                return
            }
            guard let activeTouch, touches.contains(activeTouch) else { return }
            send(.dragged(samples(for: activeTouch, in: event, includePredicted: true)), event)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            if let singleNavigationTouch, touches.contains(singleNavigationTouch) {
                navigationTouches.removeValue(forKey: ObjectIdentifier(singleNavigationTouch))
                self.singleNavigationTouch = nil
                lastSingleNavigationPoint = nil
                return
            }
            for touch in touches { navigationTouches.removeValue(forKey: ObjectIdentifier(touch)) }
            if navigationTouches.count < 2 {
                if let center = lastNavigationCenter {
                    send(
                        .magnified(
                            MaskNativeMagnification(point: center, factor: 1, phase: .ended)), event
                    )
                }
                lastNavigationCenter = nil
                lastNavigationDistance = nil
            } else if activeTouch?.type != .pencil {
                updateNavigation(event)
            }
            guard let activeTouch, touches.contains(activeTouch) else { return }
            self.activeTouch = nil
            // `.ended` carries one sample, so anything coalesced before it goes out as a drag first.
            let actual = samples(for: activeTouch, in: event, includePredicted: false)
            if actual.count > 1 { send(.dragged(Array(actual.dropLast())), event) }
            send(.ended(actual.last), event)
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            if let singleNavigationTouch, touches.contains(singleNavigationTouch) {
                navigationTouches.removeValue(forKey: ObjectIdentifier(singleNavigationTouch))
                self.singleNavigationTouch = nil
                lastSingleNavigationPoint = nil
                return
            }
            for touch in touches { navigationTouches.removeValue(forKey: ObjectIdentifier(touch)) }
            if let center = lastNavigationCenter {
                send(
                    .magnified(MaskNativeMagnification(point: center, factor: 1, phase: .ended)),
                    event)
            }
            lastNavigationCenter = nil
            lastNavigationDistance = nil
            guard let activeTouch, touches.contains(activeTouch) else { return }
            self.activeTouch = nil
            send(.cancelled, event)
        }

        private func updateNavigation(_ event: UIEvent?) {
            let points = navigationTouches.values.prefix(2).map { $0.location(in: self) }
            guard points.count == 2 else { return }
            let center = CGPoint(
                x: (points[0].x + points[1].x) / 2,
                y: (points[0].y + points[1].y) / 2)
            let distance = hypot(points[1].x - points[0].x, points[1].y - points[0].y)
            if let previousCenter = lastNavigationCenter {
                send(
                    .translated(
                        MaskNativeTranslation(
                            point: center,
                            delta: CGSize(
                                width: center.x - previousCenter.x,
                                height: center.y - previousCenter.y))), event)
            }
            if let previousDistance = lastNavigationDistance, previousDistance > 0 {
                send(
                    .magnified(
                        MaskNativeMagnification(
                            point: center, factor: Double(distance / previousDistance),
                            phase: .changed)), event)
            } else {
                send(
                    .magnified(MaskNativeMagnification(point: center, factor: 1, phase: .began)),
                    event)
            }
            lastNavigationCenter = center
            lastNavigationDistance = distance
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
