#if os(macOS)
import CoreImage
import MetalKit
import SwiftUI

/// Persistent CAMetalLayer/MTKView destination for the completed preview texture.
struct PreviewSurfaceView: NSViewRepresentable {
    let surface: PreviewSurface
    var navigation: CanvasNavigation = CanvasNavigation()
    /// Point-space visible area inside the stable, top-aligned drawable.
    var viewportSize: CGSize?
    var onScrollZoom: ((CGFloat, CGPoint, CGSize) -> Void)?
    var onDoubleClick: ((CGPoint, CGSize) -> Void)?
    var onCanvasInteractionBegan: (() -> Void)?
    var onCanvasInteractionEnded: (() -> Void)?
    var onPan: ((CGSize, CGSize) -> Void)?
    var onMagnify: ((CGFloat, CGPoint, CGSize) -> Void)?
    var isWhiteBalanceSampling = false
    var onWhiteBalanceSamplePoint: ((CGPoint, CGSize, Bool) -> Void)?
    /// The drawable reports backing pixels, which is the only reliable size across mixed-DPI
    /// windows and side-by-side panels. SwiftUI point geometry is not sufficient here.
    var onDrawableSizeChange: ((CGSize) -> Void)?
    /// Supplies the clamped navigation state after source/viewport geometry is reconciled.
    var onCanvasGeometryChange: ((CGSize) -> CanvasNavigation?)?
    /// Crop-mode Straighten is deliberately a view-space transform. The render request remains
    /// unstraightened so the photo can turn beneath the stable, axis-aligned crop overlay.
    var viewSpaceRotationAngle: Double = 0
    /// When true, the MTKView declines AppKit hit testing so an overlay (crop) can own pointer
    /// input. SwiftUI `allowsHitTesting(false)` is not enough on its own because the representable
    /// still participates in the NSView hit-test walk.
    var ignoresHits: Bool = false
    var reduceMotion: Bool = false

    /// The canvas is sized by its surrounding SwiftUI frames. Supplying that proposal directly
    /// avoids asking AppKit to infer an intrinsic size for MTKView during layout.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MTKView, context: Context) -> CGSize? {
        Self.layoutSize(for: proposal)
    }

    static func layoutSize(for proposal: ProposedViewSize) -> CGSize {
        CGSize(width: proposedDimension(proposal.width), height: proposedDimension(proposal.height))
    }

    private static func proposedDimension(_ dimension: CGFloat?) -> CGFloat {
        guard let dimension, dimension.isFinite else { return 1 }
        return dimension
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
        view.onEffectiveAppearanceChange = { [weak coordinator = context.coordinator] appearance in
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

    @MainActor final class Coordinator: NSObject, MTKViewDelegate {
        let context: CIContext = RenderEngine.presentationContext
        let device: MTLDevice = RenderEngine.presentationDevice
        let commandQueue: MTLCommandQueue = RenderEngine.presentationQueue
        weak var surface: PreviewSurface?
        weak var view: MTKView?
        var navigation = CanvasNavigation()
        var viewSpaceRotationAngle: Double = 0
        var onDrawableSizeChange: ((CGSize) -> Void)?
        var onCanvasGeometryChange: ((CGSize) -> CanvasNavigation?)?
        private var lastDrawnRevision: UInt64?
        private var lastDrawnNavigation: CanvasNavigation?
        private var lastDrawnViewSpaceRotationAngle: Double?
        private var lastDrawnTextureGeneration: UInt64?
        private var lastDrawableSize: (width: Int, height: Int)?
        private var lastDrawnViewportSize: CGSize?
        /// A drawable can be skipped after its command buffer has been submitted. Remember which
        /// draw needs replaying so the completion handler cannot mark the skipped revision as the
        /// settled frame and suppress the retry.
        private var skippedDrawNeedsRetry = false
        /// A paused MTKView is explicitly invalidated for each retry. Keep that invalidation
        /// coalesced and paced to the next main-runloop turn; otherwise an occluded view can
        /// manufacture an unbounded stream of drawable submissions.
        private var retryTask: Task<Void, Never>?
        private var retryScheduled = false
        private var skippedPresentationRevision: UInt64?
        private var consecutiveSkippedDraws = 0
        private var skippedDrawRetriesSuppressed = false
        /// Set by `stopDisplayObservation`. A draw completing after teardown must not schedule a
        /// retry for a view the representable has already dismantled.
        private var isStopped = false
        /// Identifies the surface attachment this coordinator draws now. It advances when a different
        /// surface is attached and when teardown stops the view, so a draw or presented callback
        /// captured under an earlier attachment can be recognized and kept away from current state.
        private(set) var attachmentGeneration: UInt64 = 0
        /// Presented callbacks from a replaced or stopped attachment. The submitting surface still settles
        /// its own confirmation; this coordinator's retry and redraw state ignores the callback.
        private(set) var fencedPresentationCallbacks = 0
        /// Supplies the drawable for one draw attempt. Production asks the view, which returns nil
        /// when the drawable pool is exhausted; a gated test substitutes nil to model that outage.
        var drawableSource: (MTKView) -> (any CAMetalDrawable)? = { $0.currentDrawable }
        fileprivate static let maximumConsecutiveSkippedDraws = 3
        /// Keep one drawable submission in flight and redraw only the newest surface state when it
        /// completes. Processing has already completed on RenderEngine's queue; this pacer bounds
        /// only the small transform/compositing pass and drawable submissions.
        private var isDrawing = false
        private var needsDisplayAfterInFlightDraw = false
        /// Textures whose mip chain this presenter has generated on the presentation queue. Only
        /// textures in the current stack are kept; the strong references also keep a retired
        /// texture's identity from being reused by a new allocation while it is still listed.
        private var mipmappedTextures: [MTLTexture] = []
        private var displayNotificationTokens: [NSObjectProtocol] = []
        private let pipeline: MTLRenderPipelineState?
        private let readbackPipeline: MTLRenderPipelineState?
        private let samplerState: MTLSamplerState?
        /// Test/debug seam: the drawable path needs this pipeline. A missing bundled `.metal`
        /// source must not abort process launch; the coordinator then uses the Core Image fallback.
        var hasPresentationPipeline: Bool { pipeline != nil }
        var hasReadbackPipeline: Bool { readbackPipeline != nil }

        private struct Vertex {
            var position: SIMD2<Float>
            var texcoord: SIMD2<Float>
        }

        private struct Uniforms {
            var transformOrigin: SIMD2<Float>
            var imageOrigin: SIMD2<Float>
            var imageSize: SIMD2<Float>
            var scale: Float
            var viewportSize: SIMD2<Float>
            var rotationCenter: SIMD2<Float>
            var rotationRadians: Float
            var alpha: Float
        }

        /// The fragment shader returns premultiplied color scaled by the transition alpha, so the
        /// source factor is `.one`; `.sourceAlpha` would apply coverage a second time and darken
        /// partially covered edges.
        static func configurePremultipliedBlending(_ attachment: MTLRenderPipelineColorAttachmentDescriptor) {
            attachment.isBlendingEnabled = true
            attachment.sourceRGBBlendFactor = .one
            attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
            attachment.sourceAlphaBlendFactor = .one
            attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
        }

        override init() {
            // The presentation shaders are precompiled by scripts/build-metal-libraries.sh into
            // KromoraPresentation.metallib. Loading library data performs no runtime source
            // compilation, keeping first-frame presentation off the Metal compiler.
            let library: MTLLibrary?
            if let url = KromoraKitResourceBundle.presentationMetallibURL() {
                library = try? RenderEngine.presentationDevice.makeLibrary(URL: url)
            } else {
                library = RenderEngine.presentationDevice.makeDefaultLibrary()
            }

            // Metal aborts in validateWithDevice when either function is nil. Keep the optional
            // pipeline and fall through to the Core Image compatibility seam instead.
            if let vertex = library?.makeFunction(name: "preview_quad_vertex"),
                let fragment = library?.makeFunction(name: "preview_quad_fragment")
            {
                let descriptor = MTLRenderPipelineDescriptor()
                descriptor.vertexFunction = vertex
                descriptor.fragmentFunction = fragment
                descriptor.colorAttachments[0].pixelFormat = PreviewSurface.presentationPixelFormat
                Self.configurePremultipliedBlending(descriptor.colorAttachments[0])
                pipeline = try? RenderEngine.presentationDevice.makeRenderPipelineState(
                    descriptor: descriptor)
                // Same shader into the 8-bit readback target used by the offscreen seam.
                descriptor.colorAttachments[0].pixelFormat = .bgra8Unorm
                readbackPipeline = try? RenderEngine.presentationDevice.makeRenderPipelineState(
                    descriptor: descriptor)
            } else {
                pipeline = nil
                readbackPipeline = nil
            }

            let samplerDescriptor = MTLSamplerDescriptor()
            samplerDescriptor.minFilter = .linear
            samplerDescriptor.magFilter = .linear
            samplerDescriptor.mipFilter = .linear
            samplerDescriptor.maxAnisotropy = 4
            samplerDescriptor.sAddressMode = .clampToEdge
            samplerDescriptor.tAddressMode = .clampToEdge
            samplerState = RenderEngine.presentationDevice.makeSamplerState(
                descriptor: samplerDescriptor)
            super.init()
        }

        /// Binds the surface this coordinator draws. A different surface starts a new attachment. The
        /// previous surface's retry budget and last-drawn marker describe its frames, and surface
        /// revisions are not unique across surfaces, so neither may carry over to this one.
        func attach(_ surface: PreviewSurface) {
            guard self.surface !== surface else { return }
            self.surface = surface
            attachmentGeneration &+= 1
            resetSkippedDrawBackoff()
            forgetLastDrawnFrame()
        }

        /// A screen move can change the drawable's backing/color space without changing the
        /// published image. Repaint the retained texture into the new drawable, while keeping the
        /// settled-frame confirmation attached to the publication rather than to each repaint.
        func startDisplayObservation() {
            isStopped = false
            guard displayNotificationTokens.isEmpty else { return }
            let center = NotificationCenter.default
            let names: [Notification.Name] = [
                NSWindow.didChangeScreenNotification,
                NSWindow.didChangeBackingPropertiesNotification,
                NSApplication.didChangeScreenParametersNotification,
                NSWindow.didChangeOcclusionStateNotification,
                NSWindow.didBecomeKeyNotification,
            ]
            displayNotificationTokens = names.map { name in
                center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.displayConfigurationChanged() }
                }
            }
        }

        func stopDisplayObservation() {
            isStopped = true
            attachmentGeneration &+= 1
            retryTask?.cancel()
            retryTask = nil
            retryScheduled = false
            let center = NotificationCenter.default
            displayNotificationTokens.forEach(center.removeObserver)
            displayNotificationTokens.removeAll()
        }

        private func displayConfigurationChanged() {
            resetSkippedDrawBackoff()
            lastDrawableSize = nil
            if isDrawing {
                needsDisplayAfterInFlightDraw = true
            } else {
                lastDrawnRevision = nil
                lastDrawnNavigation = nil
                lastDrawnViewSpaceRotationAngle = nil
                lastDrawnTextureGeneration = nil
            }
            view?.setNeedsDisplay(view?.bounds ?? .zero)
        }

        /// Explicit seam for a visibility/occlusion observer. Notification-driven display
        /// changes use the same path, and tests can model a restore without requiring a window.
        func visibilityDidChange() {
            displayConfigurationChanged()
        }

        private static func metalFrames(in stack: PreviewSurface.PresentationStack) -> [PreviewSurface.PresentationFrame] {
            var frames: [PreviewSurface.PresentationFrame] = []
            if let transition = stack.transition {
                frames.append(transition)
            }
            if let underlay = stack.underlay, underlay.texture != nil, underlay.textureExtent != nil {
                frames.append(underlay)
            }
            if stack.detail.texture != nil, stack.detail.textureExtent != nil {
                frames.append(stack.detail)
            } else if let held = stack.heldDetail {
                frames.append(held)
            }
            return frames
        }

        private static func textureGeneration(for stack: PreviewSurface.PresentationStack) -> UInt64 {
            stack.detail.generation &+ (stack.underlay?.generation ?? 0)
        }

        /// True when a draw at `scale` drawn pixels per point samples `texture` below its own
        /// resolution. Texels per drawn pixel above one is minification, the only case that reads
        /// the mip chain; at 1:1 or magnified the sampler's level of detail stays at zero.
        static func isMinified(texture: MTLTexture, imageSize: CGSize, scale: CGFloat) -> Bool {
            guard scale > 0, imageSize.width > 0, imageSize.height > 0 else { return true }
            let texelsPerPointX = CGFloat(texture.width) / imageSize.width
            let texelsPerPointY = CGFloat(texture.height) / imageSize.height
            return max(texelsPerPointX, texelsPerPointY) / scale > 1
        }

        /// Build the mip chain of each texture this draw minifies, once per texture, and return the
        /// textures it built. Textures drawn at 1:1 or larger never pay for mip generation.
        private func prepareMipmaps(
            for frames: [PreviewSurface.PresentationFrame], destination: CGRect,
            rotation: Double, commandBuffer: MTLCommandBuffer
        ) -> [MTLTexture] {
            mipmappedTextures.removeAll { cached in
                !frames.contains { $0.texture === cached }
            }
            var targets: [MTLTexture] = []
            for frame in frames {
                guard let texture = frame.texture, texture.mipmapLevelCount > 1,
                    let textureExtent = frame.textureExtent,
                    !mipmappedTextures.contains(where: { $0 === texture }),
                    !targets.contains(where: { $0 === texture }),
                    let uniforms = Self.quadGeometry(
                        imageExtent: frame.layoutImageExtent ?? textureExtent,
                        navigation: frame.navigation, destination: destination,
                        virtualExtent: frame.presentationImageExtent,
                        viewSpaceRotationAngle: rotation, alpha: frame.alpha),
                    Self.isMinified(
                        texture: texture,
                        imageSize: CGSize(
                            width: CGFloat(uniforms.imageSize.x),
                            height: CGFloat(uniforms.imageSize.y)),
                        scale: CGFloat(uniforms.scale))
                else { continue }
                targets.append(texture)
            }
            guard !targets.isEmpty, let blit = commandBuffer.makeBlitCommandEncoder() else {
                return []
            }
            for texture in targets {
                blit.generateMipmaps(for: texture)
            }
            blit.endEncoding()
            return targets
        }

        private func encode(
            _ frames: [PreviewSurface.PresentationFrame], destination: CGRect, rotation: Double,
            encoder: MTLRenderCommandEncoder, readback: Bool = false
        ) {
            guard let pipeline = readback ? readbackPipeline : pipeline, let samplerState
            else { return }
            encoder.setRenderPipelineState(pipeline)
            encoder.setFragmentSamplerState(samplerState, index: 0)
            for frame in frames {
                guard let texture = frame.texture,
                    let textureExtent = frame.textureExtent,
                    var uniforms = Self.quadGeometry(
                        imageExtent: frame.layoutImageExtent ?? textureExtent,
                        navigation: frame.navigation,
                        destination: destination,
                        virtualExtent: frame.presentationImageExtent,
                        viewSpaceRotationAngle: rotation, alpha: frame.alpha
                    )
                else { continue }
                // Metal copies each `setBytes` payload into the encoder during the call, so the
                // quad allocates no MTLBuffer and nothing it references can be overwritten while
                // the command buffer is in flight. Each payload is far below the 4 KB limit.
                Self.quadVertices.withUnsafeBytes { rawBuffer in
                    encoder.setVertexBytes(
                        rawBuffer.baseAddress!, length: rawBuffer.count, index: 0)
                }
                encoder.setVertexBytes(
                    &uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                encoder.setFragmentBytes(
                    &uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                encoder.setFragmentTexture(texture, index: 0)
                encoder.drawPrimitives(
                    type: .triangleStrip, vertexStart: 0,
                    vertexCount: Self.quadVertices.count)
            }
        }

        func draw(in view: MTKView) {
            self.view = view
            guard !isDrawing else {
                // A publication or texture can arrive while the previous command buffer is still
                // committing. Dropping that display request left the new edit in `surface.image`
                // and the previous photo on the drawable.
                needsDisplayAfterInFlightDraw = true
                return
            }
            guard let surface else { return }
            // The drawable is written in the published frame's space (texture blit and the Core
            // Image fallback alike), so the layer tag must follow it rather than a global default.
            let frameColorSpace = surface.space.cgColorSpace
            if view.colorspace?.name != frameColorSpace.name { view.colorspace = frameColorSpace }
            let drawableAcquisitionStart = LiveEditTelemetryClock.now
            guard let drawable = drawableSource(view),
                let commandBuffer = commandQueue.makeCommandBuffer()
            else {
                drawUnavailable(surface: surface)
                return
            }

            let drawableAcquisitionMS = max(
                0, (LiveEditTelemetryClock.now - drawableAcquisitionStart) * 1_000
            )

            let drawableSize = (drawable.texture.width, drawable.texture.height)
            let backingSize = CGSize(width: drawableSize.0, height: drawableSize.1)
            let viewportBackingSize = Self.viewportBackingSize(in: view, drawableSize: backingSize)
            if let updatedNavigation = onCanvasGeometryChange?(viewportBackingSize) {
                navigation = updatedNavigation
            }
            onDrawableSizeChange?(backingSize)
            guard let stack = surface.presentationStack(
                for: navigation, viewport: viewportBackingSize
            ) else { return }
            let frame = stack.detail
            let drawNavigation = frame.navigation
            let drawTextureGeneration = Self.textureGeneration(for: stack)
            let sameDrawableSize =
                lastDrawableSize?.width == drawableSize.0
                && lastDrawableSize?.height == drawableSize.1
            let sameTextureGeneration =
                lastDrawnTextureGeneration == drawTextureGeneration
            let sameViewSpaceRotation =
                lastDrawnViewSpaceRotationAngle.map {
                    abs($0 - viewSpaceRotationAngle) <= 0.000001
                } ?? false
            // A pan/zoom/fit change does not bump `surface.revision` — it is presentation-only
            // and deliberately does not wait for a new render — so it must independently trigger
            // a redraw here, or dragging the image would have no visible effect until some other
            // change (an edit, a settled render) happened to bump the revision.
            guard
                surface.revision != lastDrawnRevision || !sameDrawableSize
                    || drawNavigation != lastDrawnNavigation || !sameTextureGeneration
                    || !sameViewSpaceRotation || viewportBackingSize != lastDrawnViewportSize
            else {
                return
            }

            let destination = CGRect(
                x: 0, y: 0,
                width: viewportBackingSize.width,
                height: viewportBackingSize.height
            )
            guard destination.width > 0, destination.height > 0,
                frame.image.extent.width > 0, frame.image.extent.height > 0,
                frame.image.extent.width.isFinite, frame.image.extent.height.isFinite
            else { return }

            let presentationRevision = surface.pendingPresentationRevision()
            if let presentationRevision {
                surface.setEffectiveDimensions(
                    revision: presentationRevision,
                    width: drawableSize.0, height: drawableSize.1)
            }
            let displayRevision = surface.pendingDisplayRevision()
            let drawRevision = surface.revision
            let drawViewSpaceRotationAngle = viewSpaceRotationAngle
            isDrawing = true
            let presentationEncodingStart = LiveEditTelemetryClock.now
            let renderPass = view.currentRenderPassDescriptor
            let appearance = view.effectiveAppearance
            let clearColor = Self.canvasBackgroundClearColor(for: appearance)
            renderPass?.colorAttachments[0].clearColor = clearColor
            renderPass?.colorAttachments[0].loadAction = .clear
            renderPass?.colorAttachments[0].storeAction = .store

            let metalFrames = Self.metalFrames(in: stack)
            // Mip levels are built only for textures this draw minifies, and before the render
            // encoder opens, because blit work cannot run inside it.
            let mipmapTargets =
                pipeline != nil && samplerState != nil
                ? prepareMipmaps(
                    for: metalFrames, destination: destination,
                    rotation: drawViewSpaceRotationAngle, commandBuffer: commandBuffer)
                : []
            // A retained complete-frame texture must not be the only thing drawn while the new
            // publication is still a Core Image image. Otherwise an edit stays on the previous
            // photo until that detail texture materializes — and never appears if it does not.
            if !metalFrames.isEmpty, pipeline != nil, samplerState != nil,
                let encoder = renderPass.flatMap({
                    commandBuffer.makeRenderCommandEncoder(descriptor: $0)
                })
            {
                Self.setViewport(destination.size, encoder: encoder)
                encode(
                    metalFrames, destination: destination, rotation: drawViewSpaceRotationAngle,
                    encoder: encoder)
                encoder.endEncoding()
            } else if let output = Self.presentationImage(
                PreviewSurface.mappedImageForPresentation(
                    frame.image, presentationImageExtent: frame.presentationImageExtent,
                    coversPresentationExtent: frame.usesRetainedCompleteFrame
                        || surface.coversPresentationExtent,
                    layoutImageExtent: frame.layoutImageExtent
                ), navigation: drawNavigation,
                destination: destination,
                virtualExtent: frame.presentationImageExtent,
                viewSpaceRotationAngle: drawViewSpaceRotationAngle,
                appearance: appearance
            ) {
                // Compatibility seam for a host without a usable Metal texture/pipeline. The
                // production path above never evaluates this graph on presentation-only redraws.
                let fullDestination = CGRect(origin: .zero, size: backingSize)
                let topAligned = output.transformed(by: CGAffineTransform(
                    translationX: 0, y: backingSize.height - destination.height))
                let background = CIImage(color: CIColor(
                    red: CGFloat(clearColor.red), green: CGFloat(clearColor.green),
                    blue: CGFloat(clearColor.blue), alpha: 1)).cropped(to: fullDestination)
                context.render(
                    topAligned.composited(over: background), to: drawable.texture,
                    commandBuffer: commandBuffer, bounds: fullDestination,
                    colorSpace: frame.space.cgColorSpace)
                RenderDiagnostics.notePresentationCoreImageEvaluation()
            } else {
                isDrawing = false
                return
            }

            // Presenting the drawable is on us. The drawable is submitted only after the complete
            // fitted frame is encoded, so a new frame cannot expose intermediate tiles.
            commandBuffer.present(drawable)
            let presentationEncodingMS = max(
                0, (LiveEditTelemetryClock.now - presentationEncodingStart) * 1_000
            )
            if let presentationRevision {
                surface.markPresentationEncoded(
                    revision: presentationRevision,
                    drawableAcquisitionMS: drawableAcquisitionMS,
                    presentationEncodingMS: presentationEncodingMS
                )
            }
            let submitted = SubmittedDraw(
                drawRevision: drawRevision, navigation: drawNavigation,
                viewSpaceRotationAngle: drawViewSpaceRotationAngle,
                drawableSize: drawableSize, viewportSize: viewportBackingSize,
                textureGeneration: drawTextureGeneration,
                presentationRevision: presentationRevision, displayRevision: displayRevision,
                attachmentGeneration: attachmentGeneration
            )
            commandBuffer.addCompletedHandler { [weak self, weak surface] commandBuffer in
                let succeeded = commandBuffer.status == .completed
                let gpuCompletion =
                    commandBuffer.gpuEndTime > 0
                    ? commandBuffer.gpuEndTime : LiveEditTelemetryClock.now
                Task { @MainActor in
                    self?.finishSubmittedDraw(
                        submitted, on: surface, succeeded: succeeded, gpuCompletion: gpuCompletion)
                }
            }
            if let revision = presentationRevision {
                let generation = attachmentGeneration
                drawable.addPresentedHandler { [weak self, weak surface] drawable in
                    let presentationTime = drawable.presentedTime
                    Task { @MainActor in
                        self?.drawableReportedPresentation(
                            revision: revision, time: presentationTime,
                            on: surface, generation: generation)
                    }
                }
            }
            commandBuffer.commit()
            // Draw first, sample second: queue the sample only after this drawable was submitted.
            // Early exits above leave it pending for the next successful draw.
            surface.encodeDeferredPresentationHistogramSample()
            // Recorded only after commit: a draw that exits before submitting must not leave a
            // texture marked as mip-mapped while its levels were never generated.
            mipmappedTextures.append(contentsOf: mipmapTargets)
            if let revision = presentationRevision {
                surface.markPresentationSubmitted(revision: revision)
            }
        }

        /// Build the bounded image graph sent to the drawable.
        ///
        /// A native-resolution candidate can be much larger than the drawable once navigation
        /// passes 100%. Leaving that transformed extent attached to the source-over graph makes
        /// Core Image's Metal destination evaluate an unnecessarily large working extent and can
        /// fail the command buffer on large sources. Clip before compositing the letterbox and
        /// clip the final result as a second explicit destination contract. The source image is
        /// never downscaled here; only pixels outside the current viewport are discarded.
        static func presentationImage(
            _ image: CIImage, navigation: CanvasNavigation, destination: CGRect,
            virtualExtent: CGRect? = nil, viewSpaceRotationAngle: Double = 0,
            appearance: NSAppearance? = nil
        ) -> CIImage? {
            guard destination.width > 0, destination.height > 0,
                destination.width.isFinite, destination.height.isFinite,
                image.extent.width > 0, image.extent.height > 0,
                image.extent.width.isFinite, image.extent.height.isFinite
            else { return nil }

            let extent = image.extent
            let transformExtent = viewSpaceExtent(
                for: virtualExtent ?? extent, angle: viewSpaceRotationAngle)
            let transform = navigation.transform(
                imageExtent: transformExtent, viewportSize: destination.size)
            guard transform.scale.isFinite, transform.scale > 0,
                transform.imageSize.width.isFinite, transform.imageSize.height.isFinite
            else {
                return nil
            }
            let presentationImage: CIImage
            if abs(viewSpaceRotationAngle) > 0.000001 {
                let radians = CGFloat(viewSpaceRotationAngle * .pi / 180)
                let center = CGPoint(x: image.extent.midX, y: image.extent.midY)
                let rotated = image.transformed(
                    by: CGAffineTransform(translationX: center.x, y: center.y)
                        .rotated(by: radians)
                        .translatedBy(x: -center.x, y: -center.y))
                let targetCenter = CGPoint(
                    x: transformExtent.midX, y: transformExtent.midY)
                presentationImage = rotated.transformed(
                    by: CGAffineTransform(
                        translationX: targetCenter.x - rotated.extent.midX,
                        y: targetCenter.y - rotated.extent.midY))
            } else {
                presentationImage = image
            }
            let transformed = presentationImage
                .transformed(by: transform.affineTransform(for: transformExtent))
            // Core Image's transformed image can sample transparent pixels just beyond its
            // finite extent while the destination compositor filters the perimeter. The Metal
            // quad clamps to the edge texel, so the fallback otherwise blends the canvas color
            // into the outer photo pixels at fractional fit scales. Extend edge samples for
            // filtering, then clip back to the original transformed bounds so framing and alpha
            // outside the image remain unchanged.
            let samplingPadding: CGFloat = 2
            let paddedExtent = presentationImage.extent.insetBy(
                dx: -samplingPadding, dy: -samplingPadding
            )
            let edgeExtended = presentationImage.clampedToExtent().cropped(to: paddedExtent)
            let displayed = edgeExtended
                .transformed(by: transform.affineTransform(for: transformExtent))
                .cropped(to: transformed.extent)
                .cropped(to: destination)
            // Resolve the dedicated canvas color against the editor view's effective appearance.
            // Resolving without that appearance is not reliable at the native presentation
            // boundary: a dark window can otherwise produce a light letterbox.
            let clear = canvasBackgroundClearColor(for: appearance)
            let background = CIImage(
                color: CIColor(
                    red: CGFloat(clear.red), green: CGFloat(clear.green),
                    blue: CGFloat(clear.blue), alpha: 1)
            ).cropped(to: destination)
            return displayed.composited(over: background).cropped(to: destination)
        }

        static func canvasBackgroundClearColor(for appearance: NSAppearance? = nil) -> MTLClearColor
        {
            let color = KromoraTheme.resolvedCanvasBackgroundColor(for: appearance)
            return MTLClearColor(
                red: Double(color.redComponent),
                green: Double(color.greenComponent),
                blue: Double(color.blueComponent), alpha: 1)
        }

        /// At an integer effective scale an unrotated quad's texels map onto whole device pixels, so
        /// the transform origin is snapped such that the quad origin lands on a pixel boundary. A
        /// fractional origin would resample 100 % half a pixel soft and shimmer while panning.
        static func pixelSnappedOrigin(
            _ origin: CGPoint, imageOrigin: CGPoint, scale: CGFloat, isRotated: Bool
        ) -> CGPoint? {
            guard !isRotated, scale >= 1, abs(scale - scale.rounded()) < 0.000_001 else {
                return nil
            }
            let quadX = origin.x + imageOrigin.x * scale
            let quadY = origin.y + imageOrigin.y * scale
            return CGPoint(
                x: origin.x + quadX.rounded() - quadX,
                y: origin.y + quadY.rounded() - quadY)
        }

        /// Every quad is the same unit square; only its uniforms vary.
        private static let quadVertices: [Vertex] = [
            Vertex(position: SIMD2(0, 0), texcoord: SIMD2(0, 0)),
            Vertex(position: SIMD2(1, 0), texcoord: SIMD2(1, 0)),
            Vertex(position: SIMD2(0, 1), texcoord: SIMD2(0, 1)),
            Vertex(position: SIMD2(1, 1), texcoord: SIMD2(1, 1)),
        ]

        private static func quadGeometry(
            imageExtent: CGRect, navigation: CanvasNavigation, destination: CGRect,
            virtualExtent: CGRect?, viewSpaceRotationAngle: Double = 0, alpha: Float = 1
        ) -> Uniforms? {
            let transformExtent = viewSpaceExtent(
                for: virtualExtent ?? imageExtent, angle: viewSpaceRotationAngle)
            let transform = navigation.transform(
                imageExtent: transformExtent, viewportSize: destination.size
            )
            guard transform.scale.isFinite, transform.scale > 0,
                transform.origin.x.isFinite, transform.origin.y.isFinite,
                imageExtent.width > 0, imageExtent.height > 0,
                imageExtent.width.isFinite, imageExtent.height.isFinite,
                destination.width > 0, destination.height > 0,
                destination.width.isFinite, destination.height.isFinite
            else { return nil }

            let isRotated = abs(viewSpaceRotationAngle) > 0.000001
            let imageOrigin = isRotated
                ? CGPoint(
                    x: (transformExtent.width - imageExtent.width) / 2,
                    y: (transformExtent.height - imageExtent.height) / 2)
                : CGPoint(
                    x: imageExtent.minX - transformExtent.minX,
                    y: imageExtent.minY - transformExtent.minY)
            var transformOrigin = transform.origin
            if let snapped = pixelSnappedOrigin(
                transformOrigin, imageOrigin: imageOrigin, scale: transform.scale,
                isRotated: isRotated)
            {
                transformOrigin = snapped
            }
            let origin = CGPoint(
                x: transformOrigin.x + imageOrigin.x * transform.scale,
                y: transformOrigin.y + imageOrigin.y * transform.scale)
            let size = CGSize(width: imageExtent.width * transform.scale,
                              height: imageExtent.height * transform.scale)
            let center = CGPoint(
                x: transformOrigin.x + transformExtent.width * transform.scale / 2,
                y: transformOrigin.y + transformExtent.height * transform.scale / 2)
            let values = [
                origin.x, origin.y, size.width, size.height,
                transform.scale, destination.width, destination.height, center.x, center.y,
                viewSpaceRotationAngle,
            ]
            guard values.allSatisfy({ $0.isFinite }) else { return nil }
            return Uniforms(
                transformOrigin: SIMD2(Float(transformOrigin.x), Float(transformOrigin.y)),
                imageOrigin: SIMD2(
                    Float(imageOrigin.x), Float(imageOrigin.y)),
                imageSize: SIMD2(Float(imageExtent.width), Float(imageExtent.height)),
                scale: Float(transform.scale),
                viewportSize: SIMD2(Float(destination.width), Float(destination.height)),
                rotationCenter: SIMD2(Float(center.x), Float(center.y)),
                // CIImage uses a y-up coordinate system while the presenter uses y-down
                // screen pixels, so the visual transform is the inverse mathematical angle.
                rotationRadians: Float(-viewSpaceRotationAngle * .pi / 180),
                alpha: alpha
            )
        }

        /// The upright crop frame is fitted against the rotated photo's AABB, while the texture
        /// itself remains an unrotated rectangle until the presentation vertex transform turns it.
        static func viewSpaceExtent(for extent: CGRect, angle: Double) -> CGRect {
            guard abs(angle) > 0.000001 else { return extent }
            return CGRect(
                origin: .zero,
                size: CropOverlayInteraction.rotatedImageExtent(of: extent.size, angle: angle))
        }

        /// What one submitted draw reports back when its command buffer completes. Captured at
        /// commit time, so a completion describes the frame it drew, not the surface's later state.
        struct SubmittedDraw: Sendable {
            let drawRevision: UInt64
            let navigation: CanvasNavigation
            let viewSpaceRotationAngle: Double
            let drawableSize: (width: Int, height: Int)
            let viewportSize: CGSize
            let textureGeneration: UInt64
            /// The publication this draw tried to present, if any, and its display confirmation.
            let presentationRevision: UInt64?
            let displayRevision: UInt64?
            /// The attachment this draw was submitted under. See `attachmentGeneration`.
            let attachmentGeneration: UInt64
        }

        /// Completion of one submitted draw, delivered on the main actor. Internal so tests can
        /// report a command-buffer failure without a GPU.
        func finishSubmittedDraw(
            _ draw: SubmittedDraw, on surface: PreviewSurface?, succeeded: Bool,
            gpuCompletion: TimeInterval
        ) {
            if let surface {
                if succeeded, let displayRevision = draw.displayRevision {
                    surface.markPresentationSucceeded(displayRevision: displayRevision)
                } else if let displayRevision = draw.displayRevision,
                    !surface.isAwaitingPresentationTexture(surfaceRevision: draw.drawRevision)
                {
                    // A failed Core Image command buffer must not poison the drawable's last valid
                    // frame. Reject only the candidate this draw attempted; a newer publication may
                    // already be waiting behind it. A texture materialization still in flight gets
                    // to draw before that rollback.
                    surface.rejectPresentation(displayRevision: displayRevision)
                }
                if let revision = draw.presentationRevision {
                    if !succeeded { surface.markPresentationFailed(revision: revision) }
                    surface.markGPUCompletion(revision: revision, time: gpuCompletion)
                }
            }
            guard isCurrentAttachment(surface, generation: draw.attachmentGeneration) else {
                finishReplacedDraw()
                return
            }
            drawingFinished(draw, succeeded: succeeded)
        }

        /// A draw submitted under an attachment this coordinator no longer shows. Its completion
        /// describes that surface, not the current one, so it only frees the in-flight slot. A draw
        /// that was deferred behind it is still owed to the current surface.
        private func finishReplacedDraw() {
            isDrawing = false
            skippedDrawNeedsRetry = false
            forgetLastDrawnFrame()
            let displayChanged = needsDisplayAfterInFlightDraw
            needsDisplayAfterInFlightDraw = false
            if displayChanged, !isStopped {
                view?.setNeedsDisplay(view?.bounds ?? .zero)
            }
        }

        private func drawingFinished(_ draw: SubmittedDraw, succeeded: Bool) {
            let retry = skippedDrawNeedsRetry
            skippedDrawNeedsRetry = false
            isDrawing = false
            let displayChanged = needsDisplayAfterInFlightDraw
            needsDisplayAfterInFlightDraw = false
            // Do not record a draw as complete until its command buffer completed successfully.
            // The surface may also have advanced while the buffer evaluated; in that case this
            // completion only frees the pacer and the newest revision is redrawn below.
            let surfaceAdvanced = surface?.revision != draw.drawRevision
            if retry || displayChanged || surfaceAdvanced || !succeeded {
                lastDrawnRevision = nil
                lastDrawnNavigation = nil
                lastDrawnViewSpaceRotationAngle = nil
                lastDrawnTextureGeneration = nil
                lastDrawableSize = nil
            } else if let surface, surface.revision == draw.drawRevision, surface.image != nil {
                lastDrawnRevision = draw.drawRevision
                lastDrawnNavigation = draw.navigation
                lastDrawnViewSpaceRotationAngle = draw.viewSpaceRotationAngle
                lastDrawnTextureGeneration = draw.textureGeneration
                lastDrawableSize = draw.drawableSize
                lastDrawnViewportSize = draw.viewportSize
            } else {
                lastDrawnRevision = nil
                lastDrawnNavigation = nil
                lastDrawnViewSpaceRotationAngle = nil
                lastDrawnTextureGeneration = nil
                lastDrawableSize = nil
            }
            // The surface may have advanced while this buffer evaluated. One redraw now consumes
            // that latest revision rather than replaying every superseded pointer update. A
            // skipped drawable uses the paced scheduler; ordinary presentation completion can
            // request the newest publication immediately.
            if retry {
                scheduleSkippedDrawRetry()
            } else if displayChanged || surfaceAdvanced {
                view?.setNeedsDisplay(view?.bounds ?? .zero)
            } else if !succeeded {
                // A failed buffer with no candidate to roll back leaves nothing new to show. An
                // immediate redraw would resubmit the same failing work, so it takes the bounded
                // retry path that skipped and unavailable draws use.
                handleSkippedDrawable(revision: draw.drawRevision)
            }
        }

        /// A draw attempt found no drawable or command buffer. Nothing was submitted, so the
        /// surface's pending publication is still the newest eligible frame. Without a retry,
        /// nothing wakes this paused view and the frame waits for the next input; with one, it
        /// presents as soon as the drawable pool returns. The retry shares the skipped-drawable bound.
        private func drawUnavailable(surface: PreviewSurface) {
            guard surface.image != nil else { return }
            surface.markDrawUnavailable()
            handleSkippedDrawable(
                revision: surface.pendingPresentationRevision() ?? surface.revision)
        }

        /// A presented callback for a drawable that was submitted for `revision` under `generation`.
        /// The submitting surface always hears it, because its confirmation records are its own and
        /// match by revision. The retry budget and redraw request belong to the attachment shown now,
        /// so a callback from a replaced, detached, or stopped attachment settles its surface and
        /// nothing else. Internal so tests can deliver a late callback without a live drawable.
        func drawableReportedPresentation(
            revision: UInt64, time: TimeInterval, on submitting: PreviewSurface?, generation: UInt64
        ) {
            // A skipped drawable from an older submitted revision says nothing about whether the
            // current publication reached a drawable. Do not let it replace that newer candidate
            // or spend its bounded retry budget.
            if time <= 0, let newestPending = submitting?.pendingPresentationRevision(),
                newestPending > revision
            {
                submitting?.ignorePresentationConfirmation()
                return
            }
            let skipped = submitting?.markDrawablePresented(revision: revision, time: time) == true
            guard isCurrentAttachment(submitting, generation: generation) else {
                fencedPresentationCallbacks &+= 1
                return
            }
            if skipped {
                handleSkippedDrawable(revision: revision)
            } else {
                drawableDidPresent(surface: submitting)
            }
        }

        /// True while `surface` is the surface this coordinator shows and `generation` is the
        /// attachment that is still live. A stopped view has no current attachment.
        private func isCurrentAttachment(_ surface: PreviewSurface?, generation: UInt64) -> Bool {
            !isStopped && generation == attachmentGeneration && surface != nil
                && surface === self.surface
        }

        /// A drawable reached the screen, so the pool is delivering again. A publication that has not
        /// yet reached a drawable gets a fresh retry budget and is drawn now. This is the resume path
        /// once a starved frame has spent its bounded retries.
        func drawableDidPresent(surface: PreviewSurface?) {
            guard let surface, surface === self.surface,
                surface.pendingPresentationRevision() != nil
            else { return }
            consecutiveSkippedDraws = 0
            skippedDrawRetriesSuppressed = false
            skippedPresentationRevision = nil
            view?.setNeedsDisplay(view?.bounds ?? .zero)
        }

        private func forgetLastDrawnFrame() {
            lastDrawnRevision = nil
            lastDrawnNavigation = nil
            lastDrawnViewSpaceRotationAngle = nil
            lastDrawnTextureGeneration = nil
            lastDrawableSize = nil
        }

        // Internal (not private) so PreviewSurfaceTests can drive the bounded-retry
        // contract directly without requiring a live drawable.
        func handleSkippedDrawable(revision: UInt64) {
            if skippedPresentationRevision != revision {
                skippedPresentationRevision = revision
                consecutiveSkippedDraws = 0
                skippedDrawRetriesSuppressed = false
            }
            consecutiveSkippedDraws += 1
            guard consecutiveSkippedDraws < Self.maximumConsecutiveSkippedDraws,
                !skippedDrawRetriesSuppressed
            else {
                skippedDrawRetriesSuppressed = true
                skippedDrawNeedsRetry = false
                retryTask?.cancel()
                retryTask = nil
                retryScheduled = false
                return
            }

            if isDrawing {
                // The presented handler and command-buffer completion can arrive in either order.
                // Let drawingFinished preserve the retry when completion is still pending.
                skippedDrawNeedsRetry = true
            } else {
                // Completion already recorded this revision as drawn; invalidate that marker so
                // the paused view does not reject the fresh-draw request as redundant.
                lastDrawnRevision = nil
                lastDrawnNavigation = nil
                lastDrawnViewSpaceRotationAngle = nil
                lastDrawableSize = nil
                scheduleSkippedDrawRetry()
            }
        }

        private func scheduleSkippedDrawRetry() {
            guard !retryScheduled, !skippedDrawRetriesSuppressed, !isStopped else { return }
            retryScheduled = true
            retryTask = Task { @MainActor [weak self] in
                // Yield once so multiple presented handlers/completion callbacks in the same
                // turn coalesce into this single invalidation.
                await Task.yield()
                guard !Task.isCancelled, let self else { return }
                self.retryScheduled = false
                self.retryTask = nil
                self.view?.setNeedsDisplay(self.view?.bounds ?? .zero)
            }
        }

        private func resetSkippedDrawBackoff() {
            retryTask?.cancel()
            retryTask = nil
            retryScheduled = false
            skippedDrawNeedsRetry = false
            skippedPresentationRevision = nil
            consecutiveSkippedDraws = 0
            skippedDrawRetriesSuppressed = false
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            lastDrawableSize = nil
            let backingSize = CGSize(
                width: size.width.rounded(.down), height: size.height.rounded(.down))
            if let updatedNavigation = onCanvasGeometryChange?(
                Self.viewportBackingSize(in: view, drawableSize: backingSize)
            ) {
                navigation = updatedNavigation
            }
            onDrawableSizeChange?(backingSize)
            view.setNeedsDisplay(view.bounds)
        }

        private static func viewportBackingSize(in view: MTKView, drawableSize: CGSize) -> CGSize {
            CanvasViewportGeometry(
                surfaceSize: view.bounds.size,
                viewportSize: (view as? PreviewMTKView)?.viewportSize
            ).backingSize(drawableSize: drawableSize)
        }

        private static func setViewport(_ size: CGSize, encoder: MTLRenderCommandEncoder) {
            encoder.setViewport(MTLViewport(
                originX: 0, originY: 0, width: size.width, height: size.height,
                znear: 0, zfar: 1))
            encoder.setScissorRect(MTLScissorRect(
                x: 0, y: 0, width: max(1, Int(size.width.rounded(.up))),
                height: max(1, Int(size.height.rounded(.up)))))
        }

        /// Encode and commit one retained presentation texture into an offscreen target using the
        /// same pipeline as the drawable path. This is an acceptance-test seam for geometry and
        /// repaint behavior on hosts without a logged-in display; it never evaluates Core Image.
        /// The caller owns synchronization: it receives the committed command buffer and decides
        /// whether to wait for it.
        func commitRetainedTextureRender(
            surface: PreviewSurface, navigation: CanvasNavigation, destinationSize: CGSize,
            viewSpaceRotationAngle: Double = 0,
            appearance: NSAppearance? = nil,
            viewportSize: CGSize? = nil
        ) -> (texture: MTLTexture, commandBuffer: MTLCommandBuffer)? {
            guard destinationSize.width > 0, destinationSize.height > 0,
                destinationSize.width.isFinite, destinationSize.height.isFinite,
                let stack = surface.presentationStack(for: navigation),
                pipeline != nil, samplerState != nil
            else { return nil }
            let metalFrames = Self.metalFrames(in: stack)
            guard !metalFrames.isEmpty else { return nil }

            let width = Int(destinationSize.width.rounded())
            let height = Int(destinationSize.height.rounded())
            guard width > 0, height > 0 else { return nil }
            let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
            )
            descriptor.usage = [.shaderRead, .renderTarget]
            descriptor.storageMode = .shared
            let viewport = CanvasViewportGeometry(
                surfaceSize: CGSize(width: width, height: height), viewportSize: viewportSize
            ).viewportSize
            let destination = CGRect(origin: .zero, size: viewport)
            guard let target = device.makeTexture(descriptor: descriptor),
                let commandBuffer = commandQueue.makeCommandBuffer()
            else { return nil }

            let mipmapTargets = prepareMipmaps(
                for: metalFrames, destination: destination,
                rotation: viewSpaceRotationAngle, commandBuffer: commandBuffer)
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = target
            pass.colorAttachments[0].clearColor = Self.canvasBackgroundClearColor(for: appearance)
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
                return nil
            }
            Self.setViewport(viewport, encoder: encoder)
            encode(
                metalFrames, destination: destination, rotation: viewSpaceRotationAngle,
                encoder: encoder, readback: true)
            encoder.endEncoding()
            commandBuffer.commit()
            mipmappedTextures.append(contentsOf: mipmapTargets)
            return (target, commandBuffer)
        }

        func appearanceDidChange(_ _: NSAppearance) {
            displayConfigurationChanged()
        }
    }
}

/// A paused MTKView still needs a display request after it first enters a window. This subclass
/// covers the case where SwiftUI's update arrived before the view had a drawable.
// Internal so the AppKit mouse-down seam can be exercised with a real NSEvent in tests.
final class PreviewMTKView: MTKView {
    var viewportSize: CGSize?
    var effectiveViewportSize: CGSize {
        CanvasViewportGeometry(surfaceSize: bounds.size, viewportSize: viewportSize).viewportSize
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
        guard CGRect(origin: .zero, size: effectiveViewportSize).contains(local) else { return nil }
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
        if event.phase == .began || (!isMagnifying && event.phase != .ended && event.phase != .cancelled)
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
        if isWhiteBalanceSampling { onWhiteBalanceSamplePoint?(point, effectiveViewportSize, false) }
    }

    override func mouseExited(with event: NSEvent) {
        let point = canvasPoint(for: event)
        if isWhiteBalanceSampling { onWhiteBalanceSamplePoint?(point, effectiveViewportSize, false) }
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
#elseif os(iOS)
import CoreImage
import MetalKit
import SwiftUI
import UIKit

/// iOS drawable host for the same published `PreviewSurface` frames used by the Mac canvas.
/// MTKView is paused and invalidated only when SwiftUI publishes or geometry changes.
struct PreviewSurfaceView: UIViewRepresentable {
    let surface: PreviewSurface
    var navigation: CanvasNavigation = CanvasNavigation()
    var viewportSize: CGSize?
    var onScrollZoom: ((CGFloat, CGPoint, CGSize) -> Void)?
    var onDoubleClick: ((CGPoint, CGSize) -> Void)?
    var onCanvasInteractionBegan: (() -> Void)?
    var onCanvasInteractionEnded: (() -> Void)?
    var onPan: ((CGSize, CGSize) -> Void)?
    var onMagnify: ((CGFloat, CGPoint, CGSize) -> Void)?
    var isWhiteBalanceSampling = false
    var onWhiteBalanceSamplePoint: ((CGPoint, CGSize, Bool) -> Void)?
    var onDrawableSizeChange: ((CGSize) -> Void)?
    var onCanvasGeometryChange: ((CGSize) -> CanvasNavigation?)?
    var viewSpaceRotationAngle: Double = 0
    var ignoresHits = false
    var reduceMotion = false

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: context.coordinator.device)
        view.delegate = context.coordinator
        view.enableSetNeedsDisplay = true
        view.isPaused = true
        view.framebufferOnly = false
        view.colorPixelFormat = PreviewSurface.presentationPixelFormat
        view.autoResizeDrawable = true
        context.coordinator.update(self, view: view)
        surface.attachPresentationLifecycle()
        surface.attachDisplayView(view)
        return view
    }

    func updateUIView(_ view: MTKView, context: Context) {
        if context.coordinator.surface !== surface {
            context.coordinator.surface?.detachDisplayView(view)
            surface.attachDisplayView(view)
        }
        context.coordinator.update(self, view: view)
        surface.setReduceMotion(reduceMotion)
        _ = surface.revision
        view.setNeedsDisplay(view.bounds)
    }

    static func dismantleUIView(_ view: MTKView, coordinator: Coordinator) {
        coordinator.stop()
        coordinator.surface?.detachDisplayView(view)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor final class Coordinator: NSObject, MTKViewDelegate {
        let device = RenderEngine.presentationDevice
        let context = RenderEngine.presentationContext
        weak var surface: PreviewSurface?
        weak var view: MTKView?
        var navigation = CanvasNavigation()
        var viewportSize: CGSize?
        var onDrawableSizeChange: ((CGSize) -> Void)?
        var onCanvasGeometryChange: ((CGSize) -> CanvasNavigation?)?
        var rotation = 0.0
        private var stopped = false
        private var drawing = false
        private var redrawPending = false
        private var lastRevision: UInt64?
        private var lastNavigation: CanvasNavigation?
        private var lastSize: CGSize?

        func update(_ representable: PreviewSurfaceView, view: MTKView) {
            self.view = view
            surface = representable.surface
            navigation = representable.navigation
            viewportSize = representable.viewportSize
            onDrawableSizeChange = representable.onDrawableSizeChange
            onCanvasGeometryChange = representable.onCanvasGeometryChange
            rotation = representable.viewSpaceRotationAngle
            stopped = false
        }

        func stop() { stopped = true; redrawPending = false }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            lastSize = nil
            let backing = CGSize(width: size.width.rounded(.down), height: size.height.rounded(.down))
            let visible = CanvasViewportGeometry(surfaceSize: view.bounds.size, viewportSize: viewportSize)
                .backingSize(drawableSize: backing)
            if let changed = onCanvasGeometryChange?(visible) { navigation = changed }
            onDrawableSizeChange?(backing)
            view.setNeedsDisplay(view.bounds)
        }

        func draw(in view: MTKView) {
            guard !stopped else { return }
            guard !drawing else { redrawPending = true; return }
            guard let surface, let drawable = view.currentDrawable,
                let buffer = RenderEngine.presentationQueue.makeCommandBuffer(),
                let stack = surface.presentationStack(for: navigation,
                    viewport: CanvasViewportGeometry(surfaceSize: view.bounds.size,
                        viewportSize: viewportSize).backingSize(drawableSize: view.drawableSize)),
                stack.detail.image.extent.width > 0, stack.detail.image.extent.height > 0
            else { return }
            let size = CGSize(width: drawable.texture.width, height: drawable.texture.height)
            let visible = CanvasViewportGeometry(surfaceSize: view.bounds.size,
                viewportSize: viewportSize).backingSize(drawableSize: size)
            if surface.revision == lastRevision, navigation == lastNavigation, size == lastSize { return }
            if let revision = surface.pendingPresentationRevision() {
                surface.setEffectiveDimensions(revision: revision, width: drawable.texture.width,
                    height: drawable.texture.height)
            }
            let pending = surface.pendingPresentationRevision()
            let display = surface.pendingDisplayRevision()
            let frame = stack.detail
            let destination = CGRect(origin: .zero, size: visible)
            let transformExtent = frame.presentationImageExtent ?? frame.image.extent
            let transform = frame.navigation.transform(
                imageExtent: transformExtent, viewportSize: destination.size)
            guard transform.scale.isFinite, transform.scale > 0 else { return }
            let image = frame.image.transformed(by: transform.affineTransform(for: transformExtent))
                .cropped(to: destination)
            context.render(image, to: drawable.texture, commandBuffer: buffer,
                bounds: CGRect(origin: .zero, size: size), colorSpace: frame.space.cgColorSpace)
            if let pending { surface.markPresentationEncoded(revision: pending,
                drawableAcquisitionMS: 0, presentationEncodingMS: 0) }
            buffer.present(drawable)
            drawing = true
            let revision = surface.revision
            let generation = surface.presentationTextureGeneration
            buffer.addCompletedHandler { [weak self, weak surface] command in
                let succeeded = command.status == .completed
                let completionTime = LiveEditTelemetryClock.now
                Task { @MainActor in
                    guard let self else { return }
                    self.drawing = false
                    if succeeded {
                        if let display { surface?.markPresentationSucceeded(displayRevision: display) }
                        if let pending {
                            _ = surface?.markDrawablePresented(revision: pending, time: completionTime)
                        }
                        if surface?.revision == revision {
                            self.lastRevision = revision; self.lastNavigation = self.navigation
                            self.lastSize = size
                        }
                    } else if let pending { surface?.rejectPresentation(displayRevision: pending) }
                    if self.redrawPending { self.redrawPending = false; self.view?.setNeedsDisplay() }
                }
            }
            if let pending {
                surface.markPresentationSubmitted(revision: pending)
            }
            buffer.commit()
            surface.encodeDeferredPresentationHistogramSample()
            _ = generation
        }
    }
}
#endif
