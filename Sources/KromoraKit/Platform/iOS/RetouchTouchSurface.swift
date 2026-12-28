#if os(iOS)
    import SwiftUI

    /// Turns touches on the photo into retouch gestures. One finger, or the Pencil, paints and
    /// moves circles; two fingers pan and zoom.
    struct RetouchTouchSurface: View {
        let viewModel: AppViewModel
        let geometry: RetouchCircleGeometry
        @State private var stroke = RetouchTouchStroke()
        /// Set between the start and end of a two-finger gesture reported by the pointer surface.
        @State private var isNavigating = false

        /// A fingertip needs a larger target for a circle than a pointer does.
        private static let touchHitRadius: CGFloat = 22

        private var state: RetouchInteractionState { viewModel.retouchInteractionState }
        private var workflow: RetouchWorkflowCoordinator { viewModel.retouchWorkflow }

        var body: some View {
            MaskPointerSurface(
                isInteractive: state.isArmed,
                policy: viewModel.settings.pencilOnlyDrawing ? .pencilOnly : .fingerAndPencil
            ) { event, modifiers in
                handle(event, modifiers: modifiers)
            }
            // A surface that is disarmed or removed mid-gesture reports no end.
            .onChange(of: state.isArmed) { _, armed in
                if !armed { setNavigating(false) }
            }
            .onDisappear {
                workflow.cancelGesture()
                setNavigating(false)
            }
        }

        private func setNavigating(_ navigating: Bool) {
            guard navigating != isNavigating else { return }
            isNavigating = navigating
            if navigating {
                viewModel.beginCanvasInteraction()
            } else {
                viewModel.endCanvasInteraction()
            }
        }

        /// The extra reach around a circle, as a fraction of the shorter source side.
        private func hitSlop(at point: CGPoint) -> Double {
            // Measured over a short offset, so perspective cannot distort the local scale.
            let probe = 0.1
            let short = min(geometry.sourceSize.width, geometry.sourceSize.height)
            guard let center = geometry.viewport(point),
                let edge = geometry.viewport(
                    CGPoint(
                        x: point.x + probe * short / max(geometry.sourceSize.width, 1), y: point.y))
            else { return 0 }
            let length = hypot(edge.x - center.x, edge.y - center.y)
            return length > 0 ? Self.touchHitRadius * probe / length : 0
        }

        private func update(_ sample: MaskNativePointerSample) {
            guard stroke.drags(to: sample.point), let point = geometry.source(sample.point) else {
                return
            }
            workflow.updateGesture(to: point, pressure: sample.pressure)
        }

        private func handle(_ event: MaskNativePointerEvent, modifiers: EventModifiers) {
            switch event {
            case .began:
                guard let sample = event.actualSamples.last else { return }
                stroke.begin(at: sample.point)
                guard let point = geometry.source(sample.point) else { return }
                workflow.beginGesture(
                    at: point, pressure: sample.pressure, modifiers: modifiers,
                    hitSlop: hitSlop(at: point))
            case .dragged:
                event.actualSamples.forEach(update)
            case .ended:
                if let sample = event.actualSamples.last { update(sample) }
                workflow.endGesture()
            case .cancelled:
                workflow.cancelGesture()
            case .magnified(let value):
                if value.phase != .changed { setNavigating(value.phase == .began) }
                viewModel.zoomCanvas(
                    by: value.factor, at: value.point, viewportSize: geometry.viewportSize)
            case .translated(let value):
                viewModel.panCanvas(by: value.delta, viewportSize: geometry.viewportSize)
            case .moved, .exited, .scrolled:
                break
            }
        }
    }
#endif
