#if os(iOS)
    import CoreImage
    import MetalKit
    import SwiftUI
    import UIKit

    // UIKit host for the shared presenter in `PreviewSurfaceView.swift`: the UIViewRepresentable, the
    // `PreviewMTKView` hit testing, native drawable scale and trait handling, and scene observation.
    // There is no second draw path here; this file only supplies what AppKit supplies on the Mac.
    //
    // Touch gestures are not wired yet. The inputs a `PreviewSurfaceView` carries for them
    // (`onScrollZoom`, `onDoubleClick`, `onPan`, `onMagnify`, `onCanvasInteractionBegan/Ended`) belong to
    // the mobile canvas interaction work in P3-05 (KRMA-1336: pinch, pan, fit/inspection zoom);
    // `onWhiteBalanceSamplePoint` belongs to P3-13 (KRMA-1344). `ignoresHits` is honored below so a
    // crop or retouch overlay can already own touches.

    extension PreviewSurfaceView {
        typealias CanvasAppearance = UITraitCollection
    }

    extension PreviewSurfaceView: UIViewRepresentable {
        func sizeThatFits(_ proposal: ProposedViewSize, uiView: MTKView, context: Context)
            -> CGSize?
        {
            Self.layoutSize(for: proposal)
        }

        func makeUIView(context: Context) -> MTKView {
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
            view.ignoresHits = ignoresHits
            view.delegate = context.coordinator
            view.enableSetNeedsDisplay = true
            view.isPaused = true
            view.framebufferOnly = false
            view.isOpaque = true
            view.colorPixelFormat = PreviewSurface.presentationPixelFormat
            view.presentationColorSpace = WorkingSpace.current.cgColorSpace
            view.autoResizeDrawable = true
            view.onEffectiveAppearanceChange = {
                [weak coordinator = context.coordinator] appearance in
                coordinator?.appearanceDidChange(appearance)
            }
            context.coordinator.startDisplayObservation()
            return view
        }

        func updateUIView(_ view: MTKView, context: Context) {
            if context.coordinator.surface !== surface {
                context.coordinator.surface?.detachDisplayView(view)
                // A replacement surface is drawn by a drawable now, so it confirms through the
                // presentation lifecycle rather than immediately.
                surface.attachPresentationLifecycle()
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
                view.ignoresHits = ignoresHits
            }
            // The delegate retries when the view is laid out and when it receives its next drawable,
            // so an update that arrives before the first drawable is not lost.
            view.setNeedsDisplay(view.bounds)
        }

        static func dismantleUIView(_ view: MTKView, coordinator: Coordinator) {
            coordinator.stopDisplayObservation()
            coordinator.surface?.detachDisplayView(view)
        }

        func makeCoordinator() -> Coordinator { Coordinator() }
    }

    extension PreviewSurfaceView.Coordinator {
        /// A scene coming back to the foreground replays a frame that was skipped or withheld while it
        /// was in the background.
        static var displayChangeNotifications: [Notification.Name] {
            [
                UIApplication.didBecomeActiveNotification,
                UIScene.willEnterForegroundNotification,
                UIScene.didActivateNotification,
            ]
        }

        static func canvasBackgroundClearColor(for appearance: UITraitCollection? = nil)
            -> MTLClearColor
        {
            var red: CGFloat = 0
            var green: CGFloat = 0
            var blue: CGFloat = 0
            var alpha: CGFloat = 0
            KromoraTheme.resolvedCanvasBackgroundColor(for: appearance)
                .getRed(&red, green: &green, blue: &blue, alpha: &alpha)
            return MTLClearColor(
                red: Double(red), green: Double(green), blue: Double(blue), alpha: 1)
        }
    }

    extension MTKView {
        /// The drawable's colour tag, held on the layer.
        var presentationColorSpace: CGColorSpace? {
            get { (layer as? CAMetalLayer)?.colorspace }
            set { (layer as? CAMetalLayer)?.colorspace = newValue }
        }

        var canvasAppearance: UITraitCollection { traitCollection }

        /// A scene in the background is not allowed to submit GPU work. A view with no scene yet (not
        /// yet in a window, or in a test) is treated as able to draw.
        var canSubmitPresentation: Bool {
            window?.windowScene?.activationState != .background
        }
    }

    /// A paused MTKView still needs a display request after it first enters a window. This subclass
    /// also gives the drawable the display's native scale, redraws when the interface style changes,
    /// and honors `ignoresHits` and the stable viewport during touch hit testing.
    final class PreviewMTKView: MTKView {
        var viewportSize: CGSize?
        var effectiveViewportSize: CGSize {
            CanvasViewportGeometry(surfaceSize: bounds.size, viewportSize: viewportSize)
                .viewportSize
        }
        var ignoresHits = false
        var onEffectiveAppearanceChange: ((UITraitCollection) -> Void)?

        override init(frame frameRect: CGRect, device: (any MTLDevice)?) {
            super.init(frame: frameRect, device: device)
            registerTraitObservation()
        }

        required init(coder: NSCoder) {
            super.init(coder: coder)
            registerTraitObservation()
        }

        private func registerTraitObservation() {
            registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitDisplayScale.self]) {
                (view: PreviewMTKView, _) in
                view.applyNativeScale()
                view.onEffectiveAppearanceChange?(view.traitCollection)
                view.setNeedsDisplay(view.bounds)
            }
        }

        /// `autoResizeDrawable` sizes the drawable as bounds times `contentScaleFactor`, so the factor
        /// is the display's native pixel density rather than the (possibly zoomed) logical scale.
        private func applyNativeScale() {
            guard let screen = window?.windowScene?.screen else { return }
            if contentScaleFactor != screen.nativeScale { contentScaleFactor = screen.nativeScale }
        }

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            guard !ignoresHits else { return nil }
            guard CGRect(origin: .zero, size: effectiveViewportSize).contains(point) else {
                return nil
            }
            return super.hitTest(point, with: event)
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            applyNativeScale()
            onEffectiveAppearanceChange?(traitCollection)
            setNeedsDisplay(bounds)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            setNeedsDisplay(bounds)
        }
    }
#endif
