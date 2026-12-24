#if os(macOS)
    import AppKit
    import CoreImage
    import MetalKit
    import SwiftUI

    // AppKit host for the shared presenter in `PreviewSurfaceView.swift`: the NSViewRepresentable,
    // the pointer/scroll/magnify input of `PreviewMTKView`, and window/appearance observation.

    extension PreviewSurfaceView {
        typealias CanvasAppearance = NSAppearance
    }

    extension PreviewSurfaceView: NSViewRepresentable {
        /// The canvas is sized by its surrounding SwiftUI frames. Supplying that proposal directly
        /// avoids asking AppKit to infer an intrinsic size for MTKView during layout.
        func sizeThatFits(_ proposal: ProposedViewSize, nsView: MTKView, context: Context)
            -> CGSize?
        {
            Self.layoutSize(for: proposal)
        }

        func makeNSView(context: Context) -> MTKView {
            let view = PreviewMTKView(frame: .zero, device: context.coordinator.device)
            surface.attachPresentationLifecycle()
            surface.attachDisplayView(view)
            surface.setReduceMotion(reduceMotion)
            context.coordinator.attach(surface)
            context.coordinator.navigation = navigation
            context.coordinator.viewSpaceRotationAngle = viewSpaceRotationAngle
            context.coordinator.onDrawableSizeChange = onDrawableSizeChange
            context.coordinator.onCanvasGeometryChange = onCanvasGeometryChange
            view.viewportSize = viewportSize
            view.onScrollZoom = onScrollZoom
            view.onDoubleClick = onDoubleClick
            view.onCanvasInteractionBegan = onCanvasInteractionBegan
            view.onCanvasInteractionEnded = onCanvasInteractionEnded
            view.onPan = onPan
            view.onMagnify = onMagnify
            view.isWhiteBalanceSampling = isWhiteBalanceSampling
            view.onWhiteBalanceSamplePoint = onWhiteBalanceSamplePoint
            view.ignoresHits = ignoresHits
            view.delegate = context.coordinator
            view.enableSetNeedsDisplay = true
            view.isPaused = true
            view.framebufferOnly = false
            view.colorPixelFormat = PreviewSurface.presentationPixelFormat
            view.colorspace = WorkingSpace.current.cgColorSpace
            view.autoResizeDrawable = true
            view.onEffectiveAppearanceChange = {
                [weak coordinator = context.coordinator] appearance in
                coordinator?.appearanceDidChange(appearance)
            }
            context.coordinator.startDisplayObservation()
            return view
        }

        func updateNSView(_ view: MTKView, context: Context) {
            if context.coordinator.surface !== surface {
                context.coordinator.surface?.detachDisplayView(view)
                surface.attachDisplayView(view)
            }
            context.coordinator.attach(surface)
            surface.setReduceMotion(reduceMotion)
            // Reading the revision makes SwiftUI call this update for every published frame.
            _ = surface.revision
            context.coordinator.navigation = navigation
            context.coordinator.viewSpaceRotationAngle = viewSpaceRotationAngle
            context.coordinator.onDrawableSizeChange = onDrawableSizeChange
            context.coordinator.onCanvasGeometryChange = onCanvasGeometryChange
            if let view = view as? PreviewMTKView {
                view.viewportSize = viewportSize
                view.onScrollZoom = onScrollZoom
                view.onDoubleClick = onDoubleClick
                view.onCanvasInteractionBegan = onCanvasInteractionBegan
                view.onCanvasInteractionEnded = onCanvasInteractionEnded
                view.onPan = onPan
                view.onMagnify = onMagnify
                view.isWhiteBalanceSampling = isWhiteBalanceSampling
                view.onWhiteBalanceSamplePoint = onWhiteBalanceSamplePoint
                view.ignoresHits = ignoresHits
            }
            // SwiftUI may call updateNSView before the MTKView has a drawable (notably while a
            // NavigationSplitView is replacing the selected image). The delegate will retry when the
            // view is laid out and when it receives its next drawable instead of losing this revision.
            view.setNeedsDisplay(view.bounds)
        }

        static func dismantleNSView(_ view: MTKView, coordinator: Coordinator) {
            coordinator.stopDisplayObservation()
            coordinator.surface?.detachDisplayView(view)
        }

        func makeCoordinator() -> Coordinator { Coordinator() }
    }

    extension PreviewSurfaceView.Coordinator {
        /// A screen move can change the drawable's backing/color space without changing the image.
        static var displayChangeNotifications: [Notification.Name] {
            [
                NSWindow.didChangeScreenNotification,
                NSWindow.didChangeBackingPropertiesNotification,
                NSApplication.didChangeScreenParametersNotification,
                NSWindow.didChangeOcclusionStateNotification,
                NSWindow.didBecomeKeyNotification,
            ]
        }

        static func canvasBackgroundClearColor(for appearance: NSAppearance? = nil) -> MTLClearColor
        {
            let color = KromoraTheme.resolvedCanvasBackgroundColor(for: appearance)
            return MTLClearColor(
                red: Double(color.redComponent),
                green: Double(color.greenComponent),
                blue: Double(color.blueComponent), alpha: 1)
        }
    }

    extension MTKView {
        /// The drawable's colour tag. `MTKView.colorspace` aliases the layer's on macOS.
        var presentationColorSpace: CGColorSpace? {
            get { colorspace }
            set { colorspace = newValue }
        }

        var canvasAppearance: NSAppearance { effectiveAppearance }

        /// A window that is not key or is occluded still presents on macOS; the occlusion and key
        /// notifications above drive the repaint, so nothing is withheld here.
        var canSubmitPresentation: Bool { true }
    }

    /// A paused MTKView still needs a display request after it first enters a window. This subclass
    /// covers the case where SwiftUI's update arrived before the view had a drawable.
    // Internal so the AppKit mouse-down seam can be exercised with a real NSEvent in tests.
    final class PreviewMTKView: MTKView {
        var viewportSize: CGSize?
        var effectiveViewportSize: CGSize {
            CanvasViewportGeometry(surfaceSize: bounds.size, viewportSize: viewportSize)
                .viewportSize
        }
        var onScrollZoom: ((CGFloat, CGPoint, CGSize) -> Void)?
        var onDoubleClick: ((CGPoint, CGSize) -> Void)?
        var onCanvasInteractionBegan: (() -> Void)?
        var onCanvasInteractionEnded: (() -> Void)?
        var onPan: ((CGSize, CGSize) -> Void)?
        var onMagnify: ((CGFloat, CGPoint, CGSize) -> Void)?
        var isWhiteBalanceSampling = false {
            didSet { updateTrackingAreas() }
        }
        /// The final argument is true for the click that commits the sample.
        var onWhiteBalanceSamplePoint: ((CGPoint, CGSize, Bool) -> Void)?
        private var pointerTrackingArea: NSTrackingArea?
        var onEffectiveAppearanceChange: ((NSAppearance) -> Void)?
        var ignoresHits = false

        /// Matches the SwiftUI `DragGesture(minimumDistance: 2)` slop so a double-click does not pan.
        private static let panSlop: CGFloat = 2
        private var dragStartPoint: CGPoint?
        private var lastDragPoint: CGPoint?
        private var isPanning = false
        private var isMagnifying = false

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard !ignoresHits else { return nil }
            var local = convert(point, from: superview)
            if !isFlipped { local.y = bounds.height - local.y }
            guard CGRect(origin: .zero, size: effectiveViewportSize).contains(local) else {
                return nil
            }
            return super.hitTest(point)
        }

        override func mouseDown(with event: NSEvent) {
            if isWhiteBalanceSampling {
                onWhiteBalanceSamplePoint?(canvasPoint(for: event), effectiveViewportSize, true)
                return
            }
            if event.clickCount == 2 {
                cancelPanWithoutEndingInteraction()
                onDoubleClick?(canvasPoint(for: event), effectiveViewportSize)
                return
            }
            let point = canvasPoint(for: event)
            dragStartPoint = point
            lastDragPoint = point
            isPanning = false
        }

        override func mouseDragged(with event: NSEvent) {
            if isWhiteBalanceSampling {
                onWhiteBalanceSamplePoint?(canvasPoint(for: event), effectiveViewportSize, false)
                return
            }
            let point = canvasPoint(for: event)
            guard let start = dragStartPoint else { return }
            if !isPanning {
                let distance = hypot(point.x - start.x, point.y - start.y)
                guard distance >= Self.panSlop else { return }
                isPanning = true
                onCanvasInteractionBegan?()
                publishPan(from: start, to: point)
                lastDragPoint = point
                return
            }
            if let last = lastDragPoint {
                publishPan(from: last, to: point)
            }
            lastDragPoint = point
        }

        override func mouseUp(with event: NSEvent) {
            if isWhiteBalanceSampling { return }
            // The last mouseDragged sample is the pointer position. mouseUp can arrive in a
            // different coordinate space than mouseDragged (SwiftUI hosting vs AppKit y-up), and
            // applying that delta inverts the vertical pan — landing near the start plus the
            // opposite of the drag. Do not pan here.
            if isPanning {
                onCanvasInteractionEnded?()
            }
            dragStartPoint = nil
            lastDragPoint = nil
            isPanning = false
        }

        override func magnify(with event: NSEvent) {
            let factor = 1 + event.magnification
            if event.phase == .began
                || (!isMagnifying && event.phase != .ended && event.phase != .cancelled)
            {
                isMagnifying = true
                onCanvasInteractionBegan?()
            }
            if factor.isFinite, factor > 0, event.phase != .ended, event.phase != .cancelled {
                onMagnify?(factor, canvasPoint(for: event), effectiveViewportSize)
            }
            if event.phase == .ended || event.phase == .cancelled {
                guard isMagnifying else { return }
                isMagnifying = false
                onCanvasInteractionEnded?()
            }
        }

        override func scrollWheel(with event: NSEvent) {
            let delta = event.scrollingDeltaY
            if delta.isFinite, abs(delta) > 0.001 {
                onScrollZoom?(pow(1.01, delta), canvasPoint(for: event), effectiveViewportSize)
            } else {
                super.scrollWheel(with: event)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            updateTrackingAreas()
            onEffectiveAppearanceChange?(effectiveAppearance)
            setNeedsDisplay(bounds)
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            onEffectiveAppearanceChange?(effectiveAppearance)
            setNeedsDisplay(bounds)
        }

        override func layout() {
            super.layout()
            updateTrackingAreas()
            setNeedsDisplay(bounds)
        }

        override func updateTrackingAreas() {
            if let pointerTrackingArea { removeTrackingArea(pointerTrackingArea) }
            pointerTrackingArea = nil
            super.updateTrackingAreas()
            let area = NSTrackingArea(
                rect: bounds,
                options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                owner: self,
                userInfo: nil
            )
            addTrackingArea(area)
            pointerTrackingArea = area
        }

        override func mouseMoved(with event: NSEvent) {
            let point = canvasPoint(for: event)
            if isWhiteBalanceSampling {
                onWhiteBalanceSamplePoint?(point, effectiveViewportSize, false)
            }
        }

        override func mouseExited(with event: NSEvent) {
            let point = canvasPoint(for: event)
            if isWhiteBalanceSampling {
                onWhiteBalanceSamplePoint?(point, effectiveViewportSize, false)
            }
        }

        private func canvasPoint(for event: NSEvent) -> CGPoint {
            var point = convert(event.locationInWindow, from: nil)
            if !isFlipped {
                point.y = bounds.height - point.y
            }
            return point
        }

        private func publishPan(from last: CGPoint, to point: CGPoint) {
            let viewport = effectiveViewportSize
            guard viewport.width > 0, viewport.height > 0 else { return }
            onPan?(
                CGSize(width: point.x - last.x, height: point.y - last.y),
                viewport
            )
        }

        private func cancelPanWithoutEndingInteraction() {
            dragStartPoint = nil
            lastDragPoint = nil
            if isPanning {
                isPanning = false
                onCanvasInteractionEnded?()
            }
        }
    }
#endif
