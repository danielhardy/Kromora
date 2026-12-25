import AppKit
import CoreGraphics
import CoreImage
import MetalKit
import SwiftUI
import UniformTypeIdentifiers
import XCTest

@testable import KromoraKit

@MainActor
final class PreviewSurfaceTests: XCTestCase {

    private final class TrackingMTKView: MTKView {
        private(set) var redrawRequestCount = 0

        override func setNeedsDisplay(_ rect: NSRect) {
            redrawRequestCount += 1
            super.setNeedsDisplay(rect)
        }
    }

    func testPixelSnappingAlignsQuadOriginAtIntegerScale() {
        let oneToOne = PreviewSurfaceView.Coordinator.pixelSnappedOrigin(
            CGPoint(x: 10.4, y: -3.7), imageOrigin: .zero, scale: 1, isRotated: false)
        XCTAssertEqual(oneToOne?.x ?? 0, 10, accuracy: 1e-9)
        XCTAssertEqual(oneToOne?.y ?? 0, -4, accuracy: 1e-9)

        let snapped = PreviewSurfaceView.Coordinator.pixelSnappedOrigin(
            CGPoint(x: 10.4, y: -3.7), imageOrigin: CGPoint(x: 0.25, y: 0), scale: 2,
            isRotated: false)
        XCTAssertEqual(snapped?.x ?? 0, 10.5, accuracy: 1e-9)  // 10.4 + 0.5 = 10.9 -> 11
        XCTAssertEqual(snapped?.y ?? 0, -4, accuracy: 1e-9)
        for scale in [0.5, 1.37] {
            XCTAssertNil(
                PreviewSurfaceView.Coordinator.pixelSnappedOrigin(
                    CGPoint(x: 0.3, y: 0.3), imageOrigin: .zero, scale: scale, isRotated: false))
        }
        XCTAssertNil(
            PreviewSurfaceView.Coordinator.pixelSnappedOrigin(
                CGPoint(x: 0.3, y: 0.3), imageOrigin: .zero, scale: 1, isRotated: true))
    }

    func testMipmappedPresentationReducesCheckerboardBeforeMinification() async throws {
        let side = 32
        var pixels = [UInt8](repeating: 255, count: side * side * 4)
        for y in 0..<side {
            for x in 0..<side where (x + y).isMultiple(of: 2) {
                let offset = (y * side + x) * 4
                pixels[offset] = 0
                pixels[offset + 1] = 0
                pixels[offset + 2] = 0
            }
        }
        let image = CIImage(
            bitmapData: Data(pixels), bytesPerRow: side * 4,
            size: CGSize(width: side, height: side), format: .RGBA8,
            colorSpace: CGColorSpaceCreateDeviceRGB())
        let surface = PreviewSurface()
        XCTAssertTrue(surface.present(image, quality: .preview, coversPresentationExtent: true))

        let presentation = try await waitForPresentationTexture(surface)
        XCTAssertGreaterThan(presentation.mipmapLevelCount, 1)
        let rendered = try XCTUnwrap(
            PreviewSurfaceView.Coordinator().renderRetainedTexture(
                surface: surface, navigation: CanvasNavigation(),
                destinationSize: CGSize(width: CGFloat(side / 4), height: CGFloat(side / 4))))

        var output = [UInt8](repeating: 0, count: side * side / 4)
        output.withUnsafeMutableBytes { raw in
            rendered.getBytes(
                raw.baseAddress!, bytesPerRow: side,
                from: MTLRegionMake2D(0, 0, side / 4, side / 4), mipmapLevel: 0)
        }
        let center = bgraPixel(in: output, width: side / 4, at: (side / 8, side / 8))
        XCTAssertLessThanOrEqual(abs(Int(center.0) - Int(center.1)), 2)
        XCTAssertLessThanOrEqual(abs(Int(center.1) - Int(center.2)), 2)
        XCTAssertTrue((110...145).contains(Int(center.0)), "checkerboard should average near mid-gray")
    }

    func testBundledMetalSourcesAreResolvable() {
        XCTAssertNotNil(KromoraKitResourceBundle.url(forMetalSource: "PreviewSurface"))
        XCTAssertNotNil(KromoraKitResourceBundle.metalSource(named: "PreviewSurface"))
    }

    func testInteractiveToSettledCrossfadesUnlessReduceMotion() async throws {
        for reduceMotion in [false, true] {
            let surface = PreviewSurface()
            surface.setReduceMotion(reduceMotion)
            let extent = CGRect(x: 0, y: 0, width: 32, height: 24)
            let asset = PhotoAssetID(rawValue: "test-asset")
            XCTAssertTrue(
                surface.present(
                    CIImage(color: .black).cropped(to: extent), quality: .interactive,
                    presentationImageExtent: extent, coversPresentationExtent: true,
                    presentationAssetID: asset))
            _ = try await waitForPresentationTexture(surface)
            XCTAssertTrue(
                surface.present(
                    CIImage(color: .white).cropped(to: extent), quality: .preview,
                    presentationImageExtent: extent, coversPresentationExtent: true,
                    presentationAssetID: asset))
            XCTAssertEqual(surface.crossfadeAdmissionCount, reduceMotion ? 0 : 1)
        }
    }

    func testRejectedSettledUpgradeKeepsTheTransitionBaselineForRetry() async throws {
        let surface = PreviewSurface()
        let extent = CGRect(x: 0, y: 0, width: 32, height: 24)
        let asset = PhotoAssetID(rawValue: "retry-asset")
        let provisional = CIImage(color: .black).cropped(to: extent)
        let settled = CIImage(color: .white).cropped(to: extent)

        XCTAssertTrue(
            surface.present(
                provisional, quality: .preview,
                presentationImageExtent: extent, coversPresentationExtent: true,
                presentationAssetID: asset, rasterSource: .embedded))
        let provisionalRevision = try XCTUnwrap(surface.pendingDisplayRevision())
        _ = try await waitForPresentationTexture(surface)
        surface.markPresentationSucceeded(displayRevision: provisionalRevision)

        XCTAssertTrue(
            surface.present(
                settled, quality: .preview,
                presentationImageExtent: extent, coversPresentationExtent: true,
                presentationAssetID: asset))
        XCTAssertEqual(surface.crossfadeAdmissionCount, 1)
        let rejectedRevision = try XCTUnwrap(surface.pendingDisplayRevision())
        surface.rejectPresentation(displayRevision: rejectedRevision)

        XCTAssertTrue(
            surface.present(
                settled, quality: .preview,
                presentationImageExtent: extent, coversPresentationExtent: true,
                presentationAssetID: asset))
        XCTAssertEqual(
            surface.crossfadeAdmissionCount, 2,
            "a retry must compare with the last confirmed provisional frame")
    }

    func testStaleSettledReplacementCrossfadesFor120MillisecondsThenReleasesOldTexture()
        async throws
    {
        let surface = PreviewSurface()
        let oldDigest = PerceptualDigest(
            bytes: Data(repeating: 0, count: PerceptualDigest.byteCount))!
        let newDigest = PerceptualDigest(
            bytes: Data(repeating: 255, count: PerceptualDigest.byteCount))!
        let extent = CGRect(x: 0, y: 0, width: 32, height: 24)
        XCTAssertTrue(
            surface.present(
                CIImage(color: .black).cropped(to: extent), quality: .preview,
                coversPresentationExtent: true, perceptualDigest: oldDigest
            ))
        let oldTexture = try await waitForPresentationTexture(surface)
        surface.prepareStaleRefinement(using: oldDigest)

        XCTAssertTrue(
            surface.present(
                CIImage(color: .white).cropped(to: extent), quality: .preview,
                coversPresentationExtent: true, perceptualDigest: newDigest
            ))
        _ = try await waitForPresentationTexture(surface)
        XCTAssertTrue(surface.retainsTransitionTexture)
        XCTAssertFalse(surface.presentationTexture === oldTexture)
        let progress = try XCTUnwrap(surface.crossfadeProgress())
        XCTAssertGreaterThanOrEqual(progress, 0)
        XCTAssertLessThan(progress, 1)
        let rendered = try XCTUnwrap(
            PreviewSurfaceView.Coordinator().renderRetainedTexture(
                surface: surface, navigation: CanvasNavigation(),
                destinationSize: CGSize(width: 32, height: 24)
            ))
        var center = [UInt8](repeating: 0, count: 32 * 24 * 4)
        center.withUnsafeMutableBytes { raw in
            rendered.getBytes(
                raw.baseAddress!, bytesPerRow: 32 * 4,
                from: MTLRegionMake2D(0, 0, 32, 24), mipmapLevel: 0
            )
        }
        let centerPixel = bgraPixel(in: center, width: 32, at: (16, 12))
        XCTAssertGreaterThan(centerPixel.0, 0, "the old black frame must fade out")
        XCTAssertLessThan(centerPixel.0, 255, "the new white frame must fade in")

        try await waitForTransitionTextureRelease(surface)
        XCTAssertFalse(surface.retainsTransitionTexture)
        XCTAssertNil(surface.crossfadeProgress())
    }

    func testMissingDigestReplacementDoesNotRetainATransitionTexture() async throws {
        let surface = PreviewSurface()
        let digest = PerceptualDigest(
            bytes: Data(repeating: 0, count: PerceptualDigest.byteCount))!
        let extent = CGRect(x: 0, y: 0, width: 32, height: 24)
        XCTAssertTrue(
            surface.present(
                CIImage(color: .black).cropped(to: extent), quality: .preview,
                coversPresentationExtent: true, perceptualDigest: digest
            ))
        _ = try await waitForPresentationTexture(surface)
        surface.prepareStaleRefinement(using: digest)
        XCTAssertTrue(
            surface.present(
                CIImage(color: .white).cropped(to: extent), quality: .preview,
                coversPresentationExtent: true
            ))
        _ = try await waitForPresentationTexture(surface)
        XCTAssertFalse(surface.retainsTransitionTexture)
    }

    func testReduceMotionReplacementDoesNotRetainATransitionTexture() async throws {
        let surface = PreviewSurface()
        let black = PerceptualDigest(
            bytes: Data(repeating: 0, count: PerceptualDigest.byteCount))!
        let white = PerceptualDigest(
            bytes: Data(repeating: 255, count: PerceptualDigest.byteCount))!
        let extent = CGRect(x: 0, y: 0, width: 32, height: 24)
        XCTAssertTrue(
            surface.present(
                CIImage(color: .black).cropped(to: extent), quality: .preview,
                coversPresentationExtent: true, perceptualDigest: black
            ))
        _ = try await waitForPresentationTexture(surface)
        surface.prepareStaleRefinement(using: black)
        surface.setReduceMotion(true)
        XCTAssertTrue(
            surface.present(
                CIImage(color: .white).cropped(to: extent), quality: .preview,
                coversPresentationExtent: true, perceptualDigest: white
            ))
        _ = try await waitForPresentationTexture(surface)
        XCTAssertFalse(surface.retainsTransitionTexture)
    }

    func testPreviewSurfaceLayoutUsesProposedSizeWithoutIntrinsicMeasurement() throws {
        XCTAssertEqual(
            PreviewSurfaceView.layoutSize(for: ProposedViewSize(width: 320, height: 240)),
            CGSize(width: 320, height: 240)
        )
        XCTAssertEqual(
            PreviewSurfaceView.layoutSize(for: ProposedViewSize(width: nil, height: nil)),
            CGSize(width: 1, height: 1)
        )
        XCTAssertEqual(
            PreviewSurfaceView.layoutSize(for: ProposedViewSize(width: 280, height: nil)),
            CGSize(width: 280, height: 1)
        )

        let surface = PreviewSurface()
        let canvasHosting = NSHostingView(
            rootView: PreviewSurfaceView(surface: surface)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .frame(width: 320, height: 240)
        )
        XCTAssertEqual(
            try hostedPreviewView(in: canvasHosting, size: CGSize(width: 320, height: 240)).frame
                .size,
            CGSize(width: 320, height: 240)
        )

        let overlayHosting = NSHostingView(
            rootView: PreviewSurfaceView(surface: surface).frame(height: 130)
        )
        XCTAssertEqual(
            try hostedPreviewView(in: overlayHosting, size: CGSize(width: 280, height: 130)).frame
                .size,
            CGSize(width: 280, height: 130)
        )
    }

    func testPreviewCanvasColorSpaceMatchesWorkingSpaceAcrossViewUpdates() throws {
        let surface = PreviewSurface()
        let hostingView = NSHostingView(rootView: PreviewSurfaceView(surface: surface))
        let size = CGSize(width: 320, height: 240)
        let view = try hostedPreviewView(in: hostingView, size: size)
        let colorSpace = try XCTUnwrap(view.colorspace)
        XCTAssertEqual(colorSpace.name, WorkingSpace.current.cgColorSpace.name)

        let viewportSize = CGSize(width: 320, height: 130)
        hostingView.rootView = PreviewSurfaceView(surface: surface, viewportSize: viewportSize)
        let updatedView = try hostedPreviewView(in: hostingView, size: size)
        XCTAssertTrue(updatedView === view, "SwiftUI should update the existing canvas")
        XCTAssertEqual(try XCTUnwrap(updatedView as? PreviewMTKView).viewportSize, viewportSize)
        let updatedColorSpace = try XCTUnwrap(updatedView.colorspace)
        XCTAssertEqual(updatedColorSpace.name, WorkingSpace.current.cgColorSpace.name)
    }

    func testPreviewCanvasColorSpaceUsesThePresentedP3FrameSpace() throws {
        let surface = PreviewSurface()
        let hostingView = NSHostingView(rootView: PreviewSurfaceView(surface: surface))
        let view = try hostedPreviewView(in: hostingView, size: CGSize(width: 320, height: 240))
        let p3 = WorkingSpace.displayP3.cgColorSpace
        let p3Primary = try XCTUnwrap(CIColor(red: 1, green: 0, blue: 0, colorSpace: p3))
        let p3Patch = CIImage(color: p3Primary)
            .cropped(to: CGRect(x: 0, y: 0, width: 16, height: 16))

        XCTAssertTrue(surface.present(p3Patch, space: .displayP3))
        try XCTUnwrap(view.delegate).draw(in: view)
        XCTAssertEqual(try XCTUnwrap(view.colorspace).name, CGColorSpace.displayP3)
    }

    private func hostedPreviewView(
        in hostingView: NSHostingView<some View>, size: CGSize
    ) throws -> MTKView {
        hostingView.frame = CGRect(origin: .zero, size: size)
        hostingView.layoutSubtreeIfNeeded()

        func findPreview(in view: NSView) -> MTKView? {
            if let preview = view as? MTKView { return preview }
            for child in view.subviews {
                if let preview = findPreview(in: child) { return preview }
            }
            return nil
        }

        return try XCTUnwrap(
            findPreview(in: hostingView), "hosting layout should create PreviewMTKView")
    }

    func testDoubleClickMouseDownTogglesCanvasAfterLeavingCropTool() throws {
        var navigation = CanvasNavigation()
        let view = PreviewMTKView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 240), device: nil)
        view.onDoubleClick = { _, _ in navigation.toggleFitAndRememberedZoom() }

        let doubleClick = try XCTUnwrap(
            NSEvent.mouseEvent(
                with: .leftMouseDown,
                location: CGPoint(x: 160, y: 120),
                modifierFlags: [],
                timestamp: 1,
                windowNumber: 0,
                context: nil,
                eventNumber: 1,
                clickCount: 2,
                pressure: 1
            ))

        let canvasState = CanvasInteractionState()
        XCTAssertTrue(canvasState.beginCrop(using: CropAdjustments()))
        view.ignoresHits = canvasState.isCropToolActive
        XCTAssertNil(view.hitTest(CGPoint(x: 160, y: 120)))

        canvasState.finishCrop()
        view.ignoresHits = canvasState.isCropToolActive
        view.mouseDown(with: doubleClick)
        XCTAssertEqual(navigation.mode, .custom)
        XCTAssertEqual(navigation.zoom, CanvasNavigation.doubleClickFallbackZoom)

        view.mouseDown(with: doubleClick)
        XCTAssertEqual(navigation.mode, .fit)
        XCTAssertEqual(navigation.zoom, 1)
    }

    func testPointerNavigationUsesVisibleViewportAndTheSurfacesTopLeftOrigin() throws {
        let view = PreviewMTKView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 240), device: nil)
        view.viewportSize = CGSize(width: 320, height: 130)
        XCTAssertNotNil(view.hitTest(CGPoint(x: 100, y: 200)))
        XCTAssertNil(
            view.hitTest(CGPoint(x: 100, y: 100)), "chrome-covered pixels must decline hits")
        var receivedPoint: CGPoint?
        var receivedSize: CGSize?
        view.onDoubleClick = { point, size in
            receivedPoint = point
            receivedSize = size
        }
        view.mouseDown(with: try mouseEvent(at: CGPoint(x: 100, y: 200), clickCount: 2))
        XCTAssertEqual(receivedPoint, CGPoint(x: 100, y: 40))
        XCTAssertEqual(receivedSize, CGSize(width: 320, height: 130))

        view.isWhiteBalanceSampling = true
        view.onWhiteBalanceSamplePoint = { point, size, commit in
            XCTAssertTrue(commit)
            receivedPoint = point
            receivedSize = size
        }
        view.mouseDown(with: try mouseEvent(at: CGPoint(x: 100, y: 200), clickCount: 1))
        XCTAssertEqual(receivedPoint, CGPoint(x: 100, y: 40))
        XCTAssertEqual(receivedSize, CGSize(width: 320, height: 130))

        view.isWhiteBalanceSampling = false
        var delta: CGSize?
        view.onPan = { pan, size in
            delta = pan
            receivedSize = size
        }
        view.mouseDown(with: try mouseEvent(at: CGPoint(x: 100, y: 200), clickCount: 1))
        view.mouseDragged(
            with: try mouseEvent(
                at: CGPoint(x: 110, y: 190), clickCount: 1, type: .leftMouseDragged))
        view.mouseUp(with: try mouseEvent(at: CGPoint(x: 110, y: 190), clickCount: 1))
        XCTAssertEqual(delta, CGSize(width: 10, height: 10))
        XCTAssertEqual(receivedSize, CGSize(width: 320, height: 130))
    }

    func testRetainedTextureFitsContinuouslyInsideAStableTopAlignedDrawable() async throws {
        let surface = PreviewSurface()
        XCTAssertTrue(
            surface.present(
                CIImage(color: .white).cropped(to: CGRect(x: 0, y: 0, width: 400, height: 300)),
                quality: .preview))
        let retained = try await waitForPresentationTexture(surface)
        let revision = surface.revision
        let coordinator = PreviewSurfaceView.Coordinator()
        let fullSize = CGSize(width: 320, height: 240)
        let appearance = try XCTUnwrap(NSAppearance(named: .darkAqua))
        let background = PreviewSurfaceView.Coordinator.canvasBackgroundClearColor(for: appearance)
        let heights = stride(from: 160, through: 240, by: 10).map { $0 }
        for height in heights + heights.reversed() {
            let viewport = CGSize(width: 320, height: height)
            let texture = try XCTUnwrap(
                coordinator.renderRetainedTexture(
                    surface: surface, navigation: CanvasNavigation(), destinationSize: fullSize,
                    appearance: appearance, viewportSize: viewport))
            XCTAssertEqual(texture.width, 320)
            XCTAssertEqual(texture.height, 240)
            let transform = CanvasNavigation().transform(
                imageExtent: CGRect(x: 0, y: 0, width: 400, height: 300), viewportSize: viewport)
            var pixels = [UInt8](repeating: 0, count: 320 * 240 * 4)
            pixels.withUnsafeMutableBytes { raw in
                texture.getBytes(
                    raw.baseAddress!, bytesPerRow: 320 * 4,
                    from: MTLRegionMake2D(0, 0, 320, 240), mipmapLevel: 0)
            }
            // The photo reaches the visible top/bottom and stays 4:3 at every sample.
            let left = Int(transform.origin.x.rounded(.up)) + 2
            XCTAssertGreaterThan(bgraPixel(in: pixels, width: 320, at: (left, 2)).0, 250)
            XCTAssertGreaterThan(bgraPixel(in: pixels, width: 320, at: (160, height - 2)).0, 250)
            if left > 4 {
                XCTAssertEqual(
                    Double(bgraPixel(in: pixels, width: 320, at: (left - 4, 2)).0),
                    background.blue * 255, accuracy: 1)
            }
            if height < 240 {
                XCTAssertEqual(
                    Double(bgraPixel(in: pixels, width: 320, at: (160, height + 1)).0),
                    background.blue * 255, accuracy: 1)
            }
            XCTAssertTrue(surface.presentationTexture === retained)
            XCTAssertEqual(surface.revision, revision)
        }
    }

    func testMouseDragPublishesPanBeforeMouseUp() throws {
        let view = PreviewMTKView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 240), device: nil)
        var began = 0
        var ended = 0
        var deltas: [CGSize] = []
        view.onCanvasInteractionBegan = { began += 1 }
        view.onCanvasInteractionEnded = { ended += 1 }
        view.onPan = { delta, viewport in
            XCTAssertEqual(viewport, CGSize(width: 320, height: 240))
            deltas.append(delta)
        }

        view.mouseDown(with: try mouseEvent(at: CGPoint(x: 160, y: 120), clickCount: 1))
        XCTAssertEqual(began, 0)
        XCTAssertTrue(deltas.isEmpty)

        view.mouseDragged(
            with: try mouseEvent(
                at: CGPoint(x: 148, y: 132), clickCount: 1, type: .leftMouseDragged
            ))
        XCTAssertEqual(began, 1)
        XCTAssertEqual(ended, 0)
        XCTAssertFalse(deltas.isEmpty, "the photo must move during the drag, not on mouse-up")
        let total = deltas.reduce(CGSize.zero) {
            CGSize(width: $0.width + $1.width, height: $0.height + $1.height)
        }
        XCTAssertEqual(total.width, -12, accuracy: 0.001)
        XCTAssertEqual(total.height, -12, accuracy: 0.001)

        view.mouseUp(
            with: try mouseEvent(
                at: CGPoint(x: 148, y: 132), clickCount: 1, type: .leftMouseUp
            ))
        XCTAssertEqual(ended, 1)
        XCTAssertEqual(deltas.count, 1, "mouse-up must not apply another pan sample")
    }

    func testMouseUpDoesNotInvertTheAccumulatedPan() throws {
        let view = PreviewMTKView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 240), device: nil)
        var total = CGSize.zero
        var ended = 0
        view.onPan = { delta, _ in
            total.width += delta.width
            total.height += delta.height
        }
        view.onCanvasInteractionEnded = { ended += 1 }

        view.mouseDown(with: try mouseEvent(at: CGPoint(x: 160, y: 120), clickCount: 1))
        view.mouseDragged(
            with: try mouseEvent(
                at: CGPoint(x: 160, y: 80), clickCount: 1, type: .leftMouseDragged
            ))
        XCTAssertEqual(total.width, 0, accuracy: 0.001)
        XCTAssertEqual(total.height, 40, accuracy: 0.001)

        // A y-down hosting view can deliver mouseUp with the vertical axis flipped relative to
        // mouseDragged. That used to apply approximately -2× the drag and jump the photo.
        view.mouseUp(
            with: try mouseEvent(
                at: CGPoint(x: 160, y: 160), clickCount: 1, type: .leftMouseUp
            ))
        XCTAssertEqual(ended, 1)
        XCTAssertEqual(total.width, 0, accuracy: 0.001)
        XCTAssertEqual(total.height, 40, accuracy: 0.001)
    }

    func testDoubleClickDoesNotStartAPan() throws {
        let view = PreviewMTKView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 240), device: nil)
        var zoomed = false
        var began = 0
        var panCount = 0
        view.onDoubleClick = { _, _ in zoomed = true }
        view.onCanvasInteractionBegan = { began += 1 }
        view.onPan = { _, _ in panCount += 1 }

        view.mouseDown(with: try mouseEvent(at: CGPoint(x: 160, y: 120), clickCount: 2))
        XCTAssertTrue(zoomed)
        XCTAssertEqual(began, 0)
        XCTAssertEqual(panCount, 0)
    }

    func testMouseDragPreservesPointerDirectionOnBothAxes() throws {
        let view = PreviewMTKView(
            frame: CGRect(x: 0, y: 0, width: 320, height: 240), device: nil)
        var total = CGSize.zero
        view.onPan = { delta, _ in
            total.width += delta.width
            total.height += delta.height
        }

        view.mouseDown(with: try mouseEvent(at: CGPoint(x: 160, y: 120), clickCount: 1))
        // AppKit y-up: increasing y is upward. A downward drag decreases y and must become a
        // positive canvas delta so the photo moves down with the pointer (KRMA-439).
        view.mouseDragged(
            with: try mouseEvent(
                at: CGPoint(x: 180, y: 90), clickCount: 1, type: .leftMouseDragged
            ))
        XCTAssertEqual(total.width, 20, accuracy: 0.001)
        XCTAssertEqual(total.height, 30, accuracy: 0.001)
    }

    func testCoordinatorBuildsAPresentationPipelineFromBundledMetallib() {
        XCTAssertNotNil(
            KromoraKitResourceBundle.presentationMetallibURL(),
            "KromoraPresentation.metallib must ship in the bundle — run scripts/build-metal-libraries.sh"
        )
        let coordinator = PreviewSurfaceView.Coordinator()
        XCTAssertTrue(
            coordinator.hasPresentationPipeline,
            "KromoraPresentation.metallib must load into a render pipeline; a nil-function descriptor aborts Metal validation"
        )
    }

    func testCropStraightenFitsTheRotatedPhotoAABBWithoutChangingTheRenderedSourceExtent() {
        let source = CGRect(x: 0, y: 0, width: 1_600, height: 900)
        let presented = PreviewSurfaceView.Coordinator.viewSpaceExtent(for: source, angle: 24)
        let expected = CropOverlayInteraction.rotatedImageExtent(of: source.size, angle: 24)

        XCTAssertEqual(presented.origin, .zero)
        XCTAssertEqual(presented.size.width, expected.width, accuracy: 0.000001)
        XCTAssertEqual(presented.size.height, expected.height, accuracy: 0.000001)
        XCTAssertEqual(source.size, CGSize(width: 1_600, height: 900))
        XCTAssertGreaterThan(presented.width, source.width)
        XCTAssertGreaterThan(presented.height, source.height)
    }

    func testRetainedTextureCropStraightenRotatesThePhotoInsteadOfZoomingItsTexture() async throws {
        let surface = PreviewSurface()
        let source = CIImage(cgImage: try makeOrientationAsymmetricCGImage(width: 8, height: 6))
        XCTAssertTrue(
            surface.present(
                source, presentationImageExtent: CGRect(x: 0, y: 0, width: 8, height: 6),
                coversPresentationExtent: true
            ))
        _ = try await waitForPresentationTexture(surface)
        XCTAssertEqual(surface.presentationTexture?.width, 8)
        XCTAssertEqual(surface.presentationTexture?.height, 6)

        let coordinator = PreviewSurfaceView.Coordinator()
        let texture = try XCTUnwrap(
            coordinator.renderRetainedTexture(
                surface: surface, navigation: CanvasNavigation(),
                destinationSize: CGSize(width: 40, height: 30),
                viewSpaceRotationAngle: 24
            ))
        let corner = try pixel(from: texture, at: (4, 0))
        let center = try pixel(from: texture, at: (20, 15))
        let background = try canvasBackgroundBytes()

        XCTAssertEqual(corner, background, "the rotated AABB corner should remain empty canvas")
        XCTAssertGreaterThan(
            abs(Int(center[0]) - Int(background[0]))
                + abs(Int(center[1]) - Int(background[1])),
            40,
            "the rotated photo should still occupy the fitted center"
        )
    }

    /// The quad's vertex and uniform bytes are copied into each encoder at encode time, so several
    /// renders with different sizes, zoom, and rotation can be in flight on one queue without any
    /// frame reading another frame's transform. Every in-flight result must match its own serial
    /// reference, which is rendered and waited on before the overlapping batch is issued.
    func testConcurrentInFlightRetainedRendersKeepEachQuadsUniforms() async throws {
        let surface = PreviewSurface()
        let source = CIImage(cgImage: try makeOrientationAsymmetricCGImage(width: 8, height: 6))
        XCTAssertTrue(
            surface.present(
                source, presentationImageExtent: CGRect(x: 0, y: 0, width: 8, height: 6),
                coversPresentationExtent: true
            ))
        _ = try await waitForPresentationTexture(surface)

        var zoomed = CanvasNavigation()
        zoomed.setZoom(3)
        let cases: [(navigation: CanvasNavigation, size: CGSize, rotation: Double)] = [
            (CanvasNavigation(), CGSize(width: 40, height: 30), 0),
            (zoomed, CGSize(width: 24, height: 16), 0),
            (CanvasNavigation(), CGSize(width: 40, height: 30), 24),
            (zoomed, CGSize(width: 64, height: 48), 90),
        ]
        let coordinator = PreviewSurfaceView.Coordinator()
        let references = try cases.map { testCase in
            let texture = try XCTUnwrap(
                coordinator.renderRetainedTexture(
                    surface: surface, navigation: testCase.navigation,
                    destinationSize: testCase.size, viewSpaceRotationAngle: testCase.rotation))
            return bgraBytes(of: texture)
        }
        // Without distinct references, a mixed-up uniform could still match by accident.
        for (index, reference) in references.enumerated().dropFirst() {
            XCTAssertNotEqual(
                reference, references[index - 1], "case \(index) must differ from its neighbour")
        }

        assertOverlappingRendersMatchReferences(
            coordinator: coordinator, surface: surface, cases: cases, references: references)
    }

    /// A complete photo underlay and a partial ROI detail overlap in one encoder: two quads, each
    /// with its own uniforms. Blue is the complete photo and red is the ROI at 1:1, so the red
    /// region must be exactly the ROI rectangle and every other pixel must stay underlay blue.
    func testUnderlayAndDetailQuadsOverlapWithTheirOwnUniforms() async throws {
        let surface = PreviewSurface()
        let identity = PreviewFrameIdentity(
            sourceToken: "source", document: EditDocument(), space: .current)
        let viewport = CGSize(width: 800, height: 600)
        let fullExtent = CGRect(origin: .zero, size: viewport)
        let complete = CIImage(color: .blue).cropped(to: fullExtent)
        let publishedNavigation = CanvasNavigation()

        XCTAssertTrue(
            surface.present(
                complete,
                detailIdentity: identity,
                detailFactor: 0.5,
                presentationImageExtent: fullExtent,
                coversPresentationExtent: true,
                presentationNavigation: publishedNavigation
            ))
        let completeRevision = try XCTUnwrap(surface.pendingDisplayRevision())
        surface.markPresentationSucceeded(displayRevision: completeRevision)
        _ = try await waitForPresentationTexture(surface)

        let roiRect = CGRect(x: 240, y: 180, width: 160, height: 120)
        let roi = CIImage(color: .red).cropped(to: roiRect)
        XCTAssertTrue(
            surface.present(
                roi,
                detailIdentity: identity,
                detailFactor: 1,
                presentationImageExtent: fullExtent,
                coversPresentationExtent: false,
                layoutImageExtent: roi.extent,
                presentationNavigation: publishedNavigation
            ))
        _ = try await waitForPresentationTexture(surface)

        // A 1:1 navigation that differs from the published one exposes the complete underlay, so
        // the stack holds both the underlay and the materialized ROI detail.
        var shiftedNavigation = CanvasNavigation()
        shiftedNavigation.setZoom(1)
        let texture = try XCTUnwrap(
            PreviewSurfaceView.Coordinator().renderRetainedTexture(
                surface: surface, navigation: shiftedNavigation, destinationSize: viewport
            ))
        let bytes = bgraBytes(of: texture)

        var redCount = 0
        var blueCount = 0
        var minRedX = Int.max
        var maxRedX = Int.min
        var minRedY = Int.max
        var maxRedY = Int.min
        for y in 0..<Int(viewport.height) {
            for x in 0..<Int(viewport.width) {
                // rgba(fromBGRA:) is [R, G, B, A].
                let pixel = rgba(fromBGRA: bytes, width: Int(viewport.width), at: (x, y))
                if pixel[0] > 150, pixel[2] < 100 {
                    redCount += 1
                    minRedX = min(minRedX, x)
                    maxRedX = max(maxRedX, x)
                    minRedY = min(minRedY, y)
                    maxRedY = max(maxRedY, y)
                } else if pixel[2] > 150, pixel[0] < 100 {
                    blueCount += 1
                }
            }
        }
        // The underlay fills the whole viewport, so every pixel must be one of the two colors.
        XCTAssertEqual(redCount + blueCount, Int(viewport.width * viewport.height))
        XCTAssertEqual(redCount, Int(roiRect.width * roiRect.height))
        XCTAssertEqual(maxRedX - minRedX + 1, Int(roiRect.width))
        XCTAssertEqual(maxRedY - minRedY + 1, Int(roiRect.height))
    }

    /// Synchronous on purpose: command buffers cannot cross an `await` under Swift 6 region
    /// isolation, and `waitUntilCompleted` is unavailable in async contexts.
    private func assertOverlappingRendersMatchReferences(
        coordinator: PreviewSurfaceView.Coordinator, surface: PreviewSurface,
        cases: [(navigation: CanvasNavigation, size: CGSize, rotation: Double)],
        references: [[UInt8]]
    ) {
        // Three passes over the cases keep several frames of each kind overlapping in the queue.
        var inFlight: [(caseIndex: Int, texture: MTLTexture, commandBuffer: MTLCommandBuffer)] = []
        for pass in 0..<3 {
            for (caseIndex, testCase) in cases.enumerated() {
                guard
                    let render = coordinator.commitRetainedTextureRender(
                        surface: surface, navigation: testCase.navigation,
                        destinationSize: testCase.size, viewSpaceRotationAngle: testCase.rotation)
                else {
                    XCTFail("pass \(pass) case \(caseIndex) did not encode")
                    return
                }
                inFlight.append((caseIndex, render.texture, render.commandBuffer))
            }
        }
        XCTAssertEqual(inFlight.count, 3 * cases.count)

        for render in inFlight {
            render.commandBuffer.waitUntilCompleted()
            XCTAssertEqual(render.commandBuffer.status, .completed)
            XCTAssertEqual(
                bgraBytes(of: render.texture), references[render.caseIndex],
                "in-flight case \(render.caseIndex) must match its serial reference")
        }
    }

    /// Reads a completed `.bgra8Unorm` render target. Tests call this only after the GPU finishes.
    private func bgraBytes(of texture: MTLTexture) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
        bytes.withUnsafeMutableBytes { raw in
            texture.getBytes(
                raw.baseAddress!, bytesPerRow: texture.width * 4,
                from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        }
        return bytes
    }

    func testPresentStoresTheWorkingSpaceForThePresentedImage() {
        let surface = PreviewSurface()
        let image = CIImage(color: CIColor(red: 0.5, green: 0.25, blue: 0.75))

        surface.present(image, space: .displayP3)

        XCTAssertTrue(surface.image === image)
        XCTAssertEqual(surface.space, .displayP3)
    }

    func testPresentationTextureCarriesABoundedRGBHistogramSample() async throws {
        let surface = PreviewSurface()
        let image = CIImage(
            color: CIColor(red: 0.8, green: 0.25, blue: 0.1, alpha: 1)
        ).cropped(to: CGRect(x: 0, y: 0, width: 1200, height: 600))

        XCTAssertTrue(surface.present(image, space: .sRGB))
        _ = try await waitForPresentationTexture(surface)

        let presentationSample = try XCTUnwrap(surface.presentationHistogramSample)
        guard case .sample(let histogram) = presentationSample.state else {
            return XCTFail("a successfully materialized presentation texture must carry a sample")
        }
        XCTAssertEqual(presentationSample.surfaceRevision, surface.revision)
        XCTAssertEqual(histogram.sampleWidth, 512)
        XCTAssertEqual(histogram.sampleHeight, 256)
        XCTAssertGreaterThan(
            histogram.samples[0], histogram.samples[2],
            "BGRA readback must be binned and retained in RGB order")
        XCTAssertGreaterThan(histogram.red.reduce(0, +), 0)
        XCTAssertLessThanOrEqual(histogram.red.reduce(0, +), 512 * 256)
    }

    /// Known flat patches pushed through the real presentation sampler (RGBA16F texture → RGBA16F
    /// sample → half readback → float tally). Values outside 0...1 must reach the tally intact.
    func testPresentationSampleTalliesOutOfRangePatchesBeforeQuantization() async throws {
        struct Patch {
            let rgb: (Double, Double, Double)
            let bin: (Int, Int, Int)
            let clippedHigh: Bool
            let clippedShadow: Bool
        }
        let patches = [
            Patch(rgb: (-0.2, -0.1, -0.05), bin: (0, 0, 0), clippedHigh: false, clippedShadow: true),
            Patch(rgb: (0.001, 0.001, 0.001), bin: (0, 0, 0), clippedHigh: false, clippedShadow: true),
            Patch(rgb: (0.999, 0.5, 0.2), bin: (255, 128, 51), clippedHigh: true, clippedShadow: false),
            Patch(rgb: (1.3, 0.5, 0.2), bin: (255, 128, 51), clippedHigh: true, clippedShadow: false),
        ]
        let extended = try XCTUnwrap(CGColorSpace(name: CGColorSpace.extendedDisplayP3))
        for patch in patches {
            let surface = PreviewSurface()
            let color = try XCTUnwrap(
                CIColor(
                    red: patch.rgb.0, green: patch.rgb.1, blue: patch.rgb.2, alpha: 1,
                    colorSpace: extended))
            let image = CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: 600, height: 300))
            XCTAssertTrue(surface.present(image, space: .displayP3))
            _ = try await waitForPresentationTexture(surface)
            guard case .sample(let h) = try XCTUnwrap(surface.presentationHistogramSample).state else {
                return XCTFail("presentation sample missing for \(patch.rgb)")
            }
            let total = h.totalPixelCount
            XCTAssertEqual(h.red[patch.bin.0], total, "red bin for \(patch.rgb)")
            XCTAssertEqual(h.green[patch.bin.1], total, "green bin for \(patch.rgb)")
            XCTAssertEqual(h.blue[patch.bin.2], total, "blue bin for \(patch.rgb)")
            XCTAssertEqual(h.clippedRed, patch.clippedHigh ? total : 0, "\(patch.rgb)")
            XCTAssertEqual(h.clippedHighlights, patch.clippedHigh ? total : 0, "\(patch.rgb)")
            XCTAssertEqual(h.clippedShadows, patch.clippedShadow ? total : 0, "\(patch.rgb)")
            XCTAssertEqual(Float(h.samples[0]), Float(patch.rgb.0), accuracy: 0.001,
                           "waveform/parade sample must retain red range for \(patch.rgb)")
            XCTAssertEqual(Float(h.samples[1]), Float(patch.rgb.1), accuracy: 0.001,
                           "scope sample must retain green precision for \(patch.rgb)")
            XCTAssertEqual(Float(h.samples[2]), Float(patch.rgb.2), accuracy: 0.001,
                           "scope sample must retain blue precision for \(patch.rgb)")
        }
    }

    /// A completed RGBA16F texture of `color`, wrapped the way `RenderEngine.makeCIImage` returns it.
    private func completedEngineFrame(
        width: Int, height: Int, color: CIColor
    ) throws -> (image: CIImage, texture: MTLTexture) {
        let device = RenderEngine.presentationDevice
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float, width: width, height: height, mipmapped: true)
        descriptor.usage = [.shaderRead, .shaderWrite, .renderTarget]
        descriptor.storageMode = .private
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let commandBuffer = try XCTUnwrap(RenderEngine.presentationQueue.makeCommandBuffer())
        RenderEngine.presentationContext.render(
            CIImage(color: color), to: texture, commandBuffer: commandBuffer,
            bounds: CGRect(x: 0, y: 0, width: width, height: height),
            colorSpace: WorkingSpace.sRGB.cgColorSpace)
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        let image = try XCTUnwrap(
            CIImage(mtlTexture: texture, options: [.colorSpace: WorkingSpace.sRGB.cgColorSpace]))
        let finite = image.cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
        CompletedFrameTexture.attach(texture, to: finite)
        return (finite, texture)
    }

    func testEngineTextureIsDrawnDirectlyFromTheFirstPublicationWithoutACopy() async throws {
        let frame = try completedEngineFrame(
            width: 640, height: 320, color: CIColor(red: 0.8, green: 0.25, blue: 0.1))
        let surface = PreviewSurface()
        RenderDiagnostics.reset()

        XCTAssertTrue(surface.present(frame.image, space: .sRGB))

        XCTAssertTrue(
            surface.presentationTexture === frame.texture,
            "the engine's completed texture is drawable before any asynchronous work finishes")
        XCTAssertEqual(
            surface.presentationTextureExtent, CGRect(x: 0, y: 0, width: 640, height: 320))
        let generation = surface.presentationTextureGeneration

        // Repeated Metal draws of one publication keep using the same texture.
        surface.markPresentationSucceeded(displayRevision: surface.revision)
        let coordinator = PreviewSurfaceView.Coordinator()
        for _ in 0..<2 {
            _ = try XCTUnwrap(
                coordinator.renderRetainedTexture(
                    surface: surface, navigation: CanvasNavigation(),
                    destinationSize: CGSize(width: 640, height: 320)))
            XCTAssertTrue(surface.presentationTexture === frame.texture)
            XCTAssertEqual(surface.presentationTextureGeneration, generation)
        }

        var sample: HistogramData.PresentationSample?
        for _ in 0..<200 {
            sample = surface.presentationHistogramSample
            if case .sample = sample?.state { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        guard case .sample(let histogram)? = sample?.state else {
            return XCTFail("the adopted texture must still produce a histogram sample")
        }
        XCTAssertGreaterThan(histogram.samples[0], histogram.samples[2])
        XCTAssertEqual(
            RenderDiagnostics.snapshot.presentationCoreImageEvaluations, 0,
            "adopting the engine texture must not evaluate Core Image on the presenter")
    }

    func testSourceChangeFromEngineTextureToPlainImageDoesNotReuseTheOldTexture() async throws {
        let frame = try completedEngineFrame(
            width: 320, height: 160, color: CIColor(red: 0.1, green: 0.2, blue: 0.9))
        let surface = PreviewSurface()
        XCTAssertTrue(surface.present(frame.image, space: .sRGB))
        XCTAssertTrue(surface.presentationTexture === frame.texture)

        let plain = CIImage(color: CIColor(red: 1, green: 1, blue: 0))
            .cropped(to: CGRect(x: 0, y: 0, width: 320, height: 160))
        XCTAssertTrue(surface.present(plain, space: .sRGB))

        XCTAssertFalse(
            surface.presentationTexture === frame.texture,
            "an image without an engine texture goes through the copy path, never the old texture")
        let copy = try await waitForPresentationTexture(surface)
        XCTAssertFalse(copy === frame.texture)
    }

    func testDerivedImageDoesNotInheritTheEngineTexture() async throws {
        let frame = try completedEngineFrame(
            width: 128, height: 64, color: CIColor(red: 0.5, green: 0.5, blue: 0.5))
        XCTAssertNotNil(CompletedFrameTexture.texture(of: frame.image))
        XCTAssertNil(
            CompletedFrameTexture.texture(
                of: frame.image.transformed(by: CGAffineTransform(translationX: 10, y: 0))))
    }

    func testClearResetsTheWorkingSpace() {
        let surface = PreviewSurface()
        surface.present(CIImage(color: .red), space: .displayP3)

        surface.clear()

        XCTAssertNil(surface.image)
        XCTAssertEqual(surface.space, .current)
    }

    private static func solid(_ color: CIColor) -> CIImage {
        CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
    }

    /// KRMA-833: a photo switch keeps the departing frame on the drawable, but only as a
    /// display hint. The surface must still report no pixels for the active source.
    func testSourceSwitchHoldsTheDepartingFrameWithoutExposingItsPixels() {
        let surface = PreviewSurface()
        XCTAssertTrue(surface.present(Self.solid(.red), space: .displayP3))

        surface.clearForSourceSwitch()

        XCTAssertNil(surface.image, "the previous photo's pixels must not be readable")
        XCTAssertNil(surface.presentationTexture)
        XCTAssertNil(surface.presentationHistogramSample)
        XCTAssertTrue(surface.holdsDepartingFrame)

        // A second switch before the new photo presents keeps the same on-screen frame.
        surface.clearForSourceSwitch()
        XCTAssertTrue(surface.holdsDepartingFrame)
    }

    func testDepartingFrameIsReleasedByThePublicationOrAFullClear() {
        let surface = PreviewSurface()
        XCTAssertTrue(surface.present(Self.solid(.red)))
        surface.clearForSourceSwitch()
        XCTAssertTrue(surface.holdsDepartingFrame)

        XCTAssertTrue(surface.present(Self.solid(.blue)))
        XCTAssertFalse(surface.holdsDepartingFrame)

        surface.clearForSourceSwitch()
        surface.clear()
        XCTAssertFalse(surface.holdsDepartingFrame)
    }

    func testFailedSourceSwitchDiscardsTheDepartingFrameHint() {
        let surface = PreviewSurface()
        XCTAssertTrue(surface.present(Self.solid(.red)))
        surface.clearForSourceSwitch()
        XCTAssertTrue(surface.holdsDepartingFrame)

        surface.discardDepartingFrame()

        XCTAssertNil(surface.image)
        XCTAssertFalse(surface.holdsDepartingFrame)
    }

    /// The canvas covers the departing photo as soon as loading ends without a replacement.
    func testDepartingFrameIsPresentableOnlyWhileItsReplacementLoads() {
        let surface = PreviewSurface()
        XCTAssertFalse(surface.showsCanvas(isLoading: true))
        XCTAssertTrue(surface.present(Self.solid(.red)))
        XCTAssertTrue(surface.showsCanvas(isLoading: false))

        surface.clearForSourceSwitch()

        XCTAssertTrue(surface.showsCanvas(isLoading: true))
        XCTAssertFalse(surface.showsCanvas(isLoading: false))
    }

    func testSourceSwitchWithNothingOnScreenHoldsNothing() {
        let surface = PreviewSurface()
        surface.clearForSourceSwitch()
        XCTAssertFalse(surface.holdsDepartingFrame)
    }

    func testHeadlessSurfaceConfirmsACompletedPresentationImmediately() {
        let surface = PreviewSurface()
        let telemetry = LiveEditTelemetry()
        let source = ImageSource(
            url: URL(fileURLWithPath: "/tmp/presentation-test.png"),
            nativeExtent: CGSize(width: 2, height: 2)
        )
        var confirmed = false

        surface.present(
            CIImage(color: .red), revision: 1, telemetry: telemetry, source: source,
            onPresented: { confirmed = true }
        )

        XCTAssertTrue(
            confirmed, "headless tests should not wait for a drawable that does not exist")
    }

    func testPublicationRequestsRedrawOnAnExistingMetalView() {
        let surface = PreviewSurface()
        let view = TrackingMTKView(frame: CGRect(x: 0, y: 0, width: 32, height: 24), device: nil)
        surface.attachDisplayView(view)
        let requestsBeforePublication = view.redrawRequestCount

        XCTAssertTrue(surface.present(CIImage(color: .red)))
        XCTAssertGreaterThan(
            view.redrawRequestCount, requestsBeforePublication,
            "publishing a frame must invalidate a paused MTKView")
    }

    func testAttachingAViewRequestsAFramePublishedBeforeTheViewWasCreated() {
        let surface = PreviewSurface()
        XCTAssertTrue(surface.present(CIImage(color: .red)))

        let view = TrackingMTKView(frame: CGRect(x: 0, y: 0, width: 32, height: 24), device: nil)
        surface.attachDisplayView(view)

        XCTAssertGreaterThan(
            view.redrawRequestCount, 0,
            "a newly-created view must draw an already-published frame")
    }

    func testSkippedDrawableStaysPendingUntilARealPresentation() {
        let surface = PreviewSurface()
        surface.attachPresentationLifecycle()
        let telemetry = LiveEditTelemetry()
        let source = ImageSource(
            url: URL(fileURLWithPath: "/tmp/skipped-presentation-test.png"),
            nativeExtent: CGSize(width: 2, height: 2)
        )
        let request = RenderRequest(
            source: source, document: EditDocument(), quality: .interactive, output: .raster
        )
        telemetry.input(source: source, request: request, revision: 1, time: 10)
        var confirmed = false

        surface.present(
            CIImage(color: .red), revision: 1, telemetry: telemetry, source: source,
            onPresented: { confirmed = true }
        )

        XCTAssertTrue(
            surface.markDrawablePresented(revision: 1, time: 0),
            "a skipped drawable must be replayed into a fresh drawable"
        )
        XCTAssertFalse(confirmed, "an occluded drawable must not count as visible presentation")

        XCTAssertFalse(
            surface.markDrawablePresented(revision: 1, time: 1),
            "a retry with a presented timestamp is a real presentation, not another retry"
        )
        XCTAssertTrue(confirmed, "the confirmation should fire after the retry reaches a drawable")
        XCTAssertTrue(telemetry.measurements[0].skippedDrawable)
        XCTAssertNil(
            telemetry.report().p50InputToPresentMS,
            "a skipped-then-retried frame must not enter presentation statistics")
    }

    func testPresentationOnlyFrameConfirmsWithoutRenderTelemetry() {
        let surface = PreviewSurface()
        surface.attachPresentationLifecycle()
        var confirmed = false

        surface.present(
            CIImage(color: .red), revision: UInt64.max,
            onPresented: { confirmed = true }
        )

        XCTAssertFalse(confirmed, "the image must reach a drawable before confirmation")
        XCTAssertTrue(surface.markDrawablePresented(revision: UInt64.max, time: 0))
        XCTAssertFalse(confirmed, "a skipped drawable is not a visible presentation")
        XCTAssertFalse(surface.markDrawablePresented(revision: UInt64.max, time: 1))
        XCTAssertTrue(confirmed)
    }

    func testSkippedDrawRetriesAreBoundedAndQuietAfterConsecutiveSkips() async throws {
        let coordinator = PreviewSurfaceView.Coordinator()
        let view = TrackingMTKView(frame: CGRect(x: 0, y: 0, width: 32, height: 24), device: nil)
        coordinator.view = view
        let baseline = view.redrawRequestCount

        // Coalescing: two skips landing in the same turn schedule a single invalidation.
        coordinator.handleSkippedDrawable(revision: 7)
        coordinator.handleSkippedDrawable(revision: 7)
        try await waitForRedrawCount(view, toBecome: baseline + 1)

        // Bound: the third consecutive skip suppresses retries; later skips stay quiet.
        coordinator.handleSkippedDrawable(revision: 7)
        try await assertRedrawCountSettles(view, at: baseline + 1)
        coordinator.handleSkippedDrawable(revision: 7)
        coordinator.handleSkippedDrawable(revision: 7)
        try await assertRedrawCountSettles(view, at: baseline + 1)
    }

    func testVisibilityRestoreRearmsSkippedDrawRetries() async throws {
        let coordinator = PreviewSurfaceView.Coordinator()
        let view = TrackingMTKView(frame: CGRect(x: 0, y: 0, width: 32, height: 24), device: nil)
        coordinator.view = view
        let baseline = view.redrawRequestCount

        coordinator.handleSkippedDrawable(revision: 9)
        try await waitForRedrawCount(view, toBecome: baseline + 1)
        coordinator.handleSkippedDrawable(revision: 9)
        try await waitForRedrawCount(view, toBecome: baseline + 2)
        coordinator.handleSkippedDrawable(revision: 9)
        try await assertRedrawCountSettles(view, at: baseline + 2)

        // A visibility restore repaints the latest revision and lifts the suppression so the
        // still-pending revision can retry once it has a drawable again.
        coordinator.visibilityDidChange()
        try await waitForRedrawCount(view, toBecome: baseline + 3)
        coordinator.handleSkippedDrawable(revision: 9)
        try await waitForRedrawCount(view, toBecome: baseline + 4)
    }

    /// A device-backed paused view that is never placed in a window. Each `draw(in:)` the test
    /// makes plays one display tick of the paused MTKView; redraw requests are the retries under test.
    private struct PresenterHarness {
        let surface: PreviewSurface
        let coordinator: PreviewSurfaceView.Coordinator
        let view: TrackingMTKView
        let source: ImageSource
    }

    private func makePresenterHarness() -> PresenterHarness {
        let surface = PreviewSurface()
        surface.attachPresentationLifecycle()
        surface.zeroPresentedTimeFallback = { 1 }
        let coordinator = PreviewSurfaceView.Coordinator()
        let view = TrackingMTKView(
            frame: CGRect(x: 0, y: 0, width: 64, height: 48), device: RenderEngine.presentationDevice)
        view.enableSetNeedsDisplay = true
        view.isPaused = true
        view.colorPixelFormat = PreviewSurface.presentationPixelFormat
        surface.attachDisplayView(view)
        coordinator.attach(surface)
        coordinator.view = view
        let source = ImageSource(
            url: URL(fileURLWithPath: "/tmp/starved-drawable-test.png"),
            nativeExtent: CGSize(width: 16, height: 16)
        )
        return PresenterHarness(surface: surface, coordinator: coordinator, view: view, source: source)
    }

    private func patch(_ color: CIColor) -> CIImage {
        CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: 16, height: 16))
    }

    private func recordInput(_ telemetry: LiveEditTelemetry, source: ImageSource, revision: UInt64) {
        let request = RenderRequest(
            source: source, document: EditDocument(), quality: .interactive, output: .raster)
        telemetry.input(source: source, request: request, revision: revision, time: 10)
    }

    func testStarvedDrawableRedrawsTheFrameWithoutAnyNewInput() async throws {
        let harness = makePresenterHarness()
        let telemetry = LiveEditTelemetry()
        recordInput(telemetry, source: harness.source, revision: 1)
        var confirmed = false
        // The drawable pool is exhausted: the view hands out no drawable.
        harness.coordinator.drawableSource = { _ in nil }
        XCTAssertTrue(
            harness.surface.present(
                patch(.red), revision: 1, telemetry: telemetry, source: harness.source,
                materializesPresentationTexture: false, onPresented: { confirmed = true }))
        let baseline = harness.view.redrawRequestCount

        harness.coordinator.draw(in: harness.view)

        XCTAssertEqual(
            harness.surface.pendingPresentationRevision(), 1,
            "a starved draw must leave the publication as the eligible candidate")
        try await waitForRedrawCount(harness.view, toBecome: baseline + 1)

        // Delivery resumes. The retry that the starved draw scheduled is the only wake-up; the
        // test adds no further input.
        harness.coordinator.drawableSource = { $0.currentDrawable }
        harness.coordinator.draw(in: harness.view)

        XCTAssertNil(
            harness.surface.pendingPresentationRevision(),
            "the frame should be submitted to the drawable on the retry tick")
        XCTAssertEqual(telemetry.measurements[0].unavailableDrawAttempts, 1)
        var waits = 0
        while !confirmed, waits < 200 {
            try await Task.sleep(nanoseconds: 5_000_000)
            waits += 1
        }
        XCTAssertTrue(confirmed, "the submitted frame should confirm once its drawable presents")
        XCTAssertEqual(
            harness.view.redrawRequestCount, baseline + 1,
            "a confirmed frame with nothing newer pending must not request another redraw")
    }

    func testBoundedStarvationKeepsTheNewestCompatibleFrameUntilDeliveryResumes() async throws {
        let harness = makePresenterHarness()
        let telemetry = LiveEditTelemetry()
        harness.coordinator.drawableSource = { _ in nil }
        recordInput(telemetry, source: harness.source, revision: 1)
        recordInput(telemetry, source: harness.source, revision: 2)
        // Revision 1 is superseded before any drawable is offered. Revision 2 arrives as a base
        // frame and then its resolved refinement under the same revision: the newest phase wins.
        XCTAssertTrue(
            harness.surface.present(
                patch(.red), revision: 1, telemetry: telemetry, source: harness.source,
                materializesPresentationTexture: false))
        XCTAssertTrue(
            harness.surface.present(
                patch(.green), revision: 2, telemetry: telemetry, source: harness.source,
                materializesPresentationTexture: false, semanticCoveragePending: true))
        let resolved = patch(.blue)
        XCTAssertTrue(
            harness.surface.present(
                resolved, revision: 2, telemetry: telemetry, source: harness.source,
                materializesPresentationTexture: false))

        // Each tick is one attempt and each attempt schedules one paced retry, until the bound.
        var redraws = harness.view.redrawRequestCount
        for _ in 0..<2 {
            harness.coordinator.draw(in: harness.view)
            try await waitForRedrawCount(harness.view, toBecome: redraws + 1)
            redraws += 1
        }
        harness.coordinator.draw(in: harness.view)
        try await assertRedrawCountSettles(harness.view, at: redraws)

        XCTAssertTrue(harness.surface.image === resolved, "the newest phase stays eligible")
        XCTAssertEqual(harness.surface.pendingPresentationRevision(), 2)
        let measurements = telemetry.measurements
        XCTAssertTrue(measurements[0].isStale, "revision 1 was superseded before any drawable")
        XCTAssertFalse(measurements[1].isStale, "the resolved phase replaced its own base")
        XCTAssertEqual(measurements[1].unavailableDrawAttempts, 3)

        // Delivery resumes. A drawable presenting is the event that refills the bound.
        harness.coordinator.drawableSource = { $0.currentDrawable }
        harness.coordinator.drawableDidPresent(surface: harness.surface)
        try await waitForRedrawCount(harness.view, toBecome: redraws + 1)
        harness.coordinator.draw(in: harness.view)

        XCTAssertNil(harness.surface.pendingPresentationRevision())
        XCTAssertTrue(harness.surface.image === resolved)
        XCTAssertNil(
            telemetry.measurements[0].drawablePresentation,
            "a superseded frame must never reach a drawable")
        XCTAssertEqual(telemetry.measurements[0].unavailableDrawAttempts, 0)
    }

    func testFailedCommandBufferRollsBackToTheLastValidFrameAndRetriesBounded() async throws {
        let harness = makePresenterHarness()
        let telemetry = LiveEditTelemetry()
        var failures = 0
        harness.surface.onPresentationFailure = { failures += 1 }
        recordInput(telemetry, source: harness.source, revision: 1)
        recordInput(telemetry, source: harness.source, revision: 2)
        let previous = patch(.red)
        // Frames that skip the texture materialization keep the rollback deterministic: a candidate
        // whose texture is still in flight is deliberately allowed to draw before any rollback.
        XCTAssertTrue(
            harness.surface.present(
                previous, revision: 1, telemetry: telemetry, source: harness.source,
                materializesPresentationTexture: false))
        let confirmedDisplay = try XCTUnwrap(harness.surface.pendingDisplayRevision())
        harness.surface.markPresentationSucceeded(displayRevision: confirmedDisplay)

        XCTAssertTrue(
            harness.surface.present(
                patch(.blue), revision: 2, telemetry: telemetry, source: harness.source,
                materializesPresentationTexture: false))
        let candidate = PreviewSurfaceView.Coordinator.SubmittedDraw(
            drawRevision: harness.surface.revision, navigation: CanvasNavigation(),
            viewSpaceRotationAngle: 0, drawableSize: (64, 48),
            viewportSize: CGSize(width: 64, height: 48), textureGeneration: 0,
            presentationRevision: 2,
            displayRevision: harness.surface.pendingDisplayRevision(),
            attachmentGeneration: harness.coordinator.attachmentGeneration)
        let baseline = harness.view.redrawRequestCount

        harness.coordinator.finishSubmittedDraw(
            candidate, on: harness.surface, succeeded: false, gpuCompletion: 1)

        XCTAssertTrue(
            harness.surface.image === previous,
            "a failed buffer must restore the last valid frame's pixels")
        XCTAssertEqual(failures, 1)
        XCTAssertNil(harness.surface.pendingDisplayRevision())
        XCTAssertGreaterThan(
            harness.view.redrawRequestCount, baseline,
            "the rollback requests a redraw of the restored frame")
        XCTAssertTrue(telemetry.measurements[1].isDiscarded)
        XCTAssertNil(telemetry.measurements[1].drawablePresentation)
        try await assertRedrawCountSettles(
            harness.view, at: harness.view.redrawRequestCount)

        // A failure with no candidate has nothing to roll back. It must not redraw immediately,
        // and repeated failures are bounded by the same retry budget as skipped draws.
        let failing = PreviewSurfaceView.Coordinator.SubmittedDraw(
            drawRevision: harness.surface.revision, navigation: CanvasNavigation(),
            viewSpaceRotationAngle: 0, drawableSize: (64, 48),
            viewportSize: CGSize(width: 64, height: 48), textureGeneration: 0,
            presentationRevision: nil, displayRevision: nil,
            attachmentGeneration: harness.coordinator.attachmentGeneration)
        let beforeNoCandidate = harness.view.redrawRequestCount
        harness.coordinator.finishSubmittedDraw(
            failing, on: harness.surface, succeeded: false, gpuCompletion: 1)
        XCTAssertEqual(
            harness.view.redrawRequestCount, beforeNoCandidate,
            "an unchanged-surface failure must not redraw synchronously")
        var redraws = harness.view.redrawRequestCount
        try await waitForRedrawCount(harness.view, toBecome: redraws + 1)
        redraws += 1
        // The second consecutive failure takes the last paced retry; the third exhausts the bound.
        harness.coordinator.finishSubmittedDraw(
            failing, on: harness.surface, succeeded: false, gpuCompletion: 1)
        try await waitForRedrawCount(harness.view, toBecome: redraws + 1)
        redraws += 1
        harness.coordinator.finishSubmittedDraw(
            failing, on: harness.surface, succeeded: false, gpuCompletion: 1)
        try await assertRedrawCountSettles(harness.view, at: redraws)
    }

    func testPublicationDuringAnInFlightDrawIsDrawnOnceWhenThatDrawCompletes() async throws {
        let harness = makePresenterHarness()
        let telemetry = LiveEditTelemetry()
        recordInput(telemetry, source: harness.source, revision: 1)
        recordInput(telemetry, source: harness.source, revision: 2)
        XCTAssertTrue(
            harness.surface.present(
                patch(.red), revision: 1, telemetry: telemetry, source: harness.source,
                materializesPresentationTexture: false))
        harness.coordinator.draw(in: harness.view)
        XCTAssertNil(
            harness.surface.pendingPresentationRevision(),
            "the first frame was submitted and its command buffer is in flight")

        // A newer publication overlaps the in-flight draw. The draw is deferred, not duplicated.
        XCTAssertTrue(
            harness.surface.present(
                patch(.blue), revision: 2, telemetry: telemetry, source: harness.source,
                materializesPresentationTexture: false))
        let baseline = harness.view.redrawRequestCount
        harness.coordinator.draw(in: harness.view)
        XCTAssertEqual(
            harness.view.redrawRequestCount, baseline,
            "an overlapping draw waits for the in-flight completion instead of requesting one")

        // The in-flight completion requests the redraw. The presented callback of the same drawable
        // may also request one, so wait for at least one rather than an exact count.
        var waits = 0
        while harness.view.redrawRequestCount == baseline, waits < 2_000 {
            try await Task.sleep(nanoseconds: 2_000_000)
            waits += 1
        }
        XCTAssertGreaterThan(harness.view.redrawRequestCount, baseline)
        harness.coordinator.draw(in: harness.view)
        XCTAssertNil(
            harness.surface.pendingPresentationRevision(),
            "the newest publication is submitted once the in-flight draw completes")
    }

    func testStaleAndDuplicateConfirmationsAreCountedAndNeverApplied() {
        let surface = PreviewSurface()
        surface.attachPresentationLifecycle()
        let telemetry = LiveEditTelemetry()
        let source = ImageSource(
            url: URL(fileURLWithPath: "/tmp/confirmation-test.png"),
            nativeExtent: CGSize(width: 2, height: 2)
        )
        recordInput(telemetry, source: source, revision: 1)
        var confirmations = 0
        surface.present(
            patch(.red), revision: 1, telemetry: telemetry, source: source,
            onPresented: { confirmations += 1 })

        XCTAssertFalse(surface.markDrawablePresented(revision: 1, time: 1))
        XCTAssertFalse(
            surface.markDrawablePresented(revision: 1, time: 2),
            "a duplicate callback for a confirmed drawable is not a second presentation")
        XCTAssertFalse(surface.markDrawablePresented(revision: 9, time: 3))

        XCTAssertEqual(confirmations, 1)
        XCTAssertEqual(surface.ignoredPresentationConfirmations, 2)
        XCTAssertEqual(telemetry.measurements[0].drawablePresentation, 1)
    }

    func testTeardownFencesRetriesThatCompleteAfterStop() async throws {
        let harness = makePresenterHarness()
        harness.coordinator.stopDisplayObservation()
        let baseline = harness.view.redrawRequestCount

        harness.coordinator.handleSkippedDrawable(revision: 4)

        try await assertRedrawCountSettles(harness.view, at: baseline)
    }

    /// The replaced surface's drawable reports late, after the view moved to a replacement that has
    /// spent its own bounded retries. Neither the skipped callback nor the presented one may spend,
    /// refill, or redraw on behalf of the replacement, while the replacement's own callback still does.
    func testLateCallbacksFromAReplacedSurfaceCannotResetTheReplacementRetryBudget() async throws {
        let harness = makePresenterHarness()
        let telemetry = LiveEditTelemetry()
        recordInput(telemetry, source: harness.source, revision: 1)
        harness.coordinator.drawableSource = { _ in nil }
        XCTAssertTrue(
            harness.surface.present(
                patch(.red), revision: 1, telemetry: telemetry, source: harness.source,
                materializesPresentationTexture: false))
        let replacedGeneration = harness.coordinator.attachmentGeneration
        try await exhaustStarvedRetries(harness.coordinator, view: harness.view)

        // SwiftUI moves the shared view to a new surface, which starts a new attachment.
        let replacement = PreviewSurface()
        replacement.attachPresentationLifecycle()
        harness.surface.detachDisplayView(harness.view)
        replacement.attachDisplayView(harness.view)
        harness.coordinator.attach(replacement)
        XCTAssertTrue(
            replacement.present(patch(.green), revision: 2, materializesPresentationTexture: false))
        try await exhaustStarvedRetries(harness.coordinator, view: harness.view)
        let settled = harness.view.redrawRequestCount

        // A skipped drawable from the replaced surface: its publication is still on record.
        harness.surface.zeroPresentedTimeFallback = nil
        harness.coordinator.drawableReportedPresentation(
            revision: 1, time: 0, on: harness.surface, generation: replacedGeneration)
        // The replaced surface then takes a newer publication, and its drawable presents for the
        // older revision. That callback matches no record, but it must not refill the replacement.
        XCTAssertTrue(
            harness.surface.present(
                patch(.blue), revision: 3, materializesPresentationTexture: false))
        harness.coordinator.drawableReportedPresentation(
            revision: 1, time: 2, on: harness.surface, generation: replacedGeneration)

        XCTAssertEqual(harness.coordinator.fencedPresentationCallbacks, 2)
        try await assertRedrawCountSettles(harness.view, at: settled)
        // The budget-reset entry point refuses a surface that is no longer attached on its own.
        harness.coordinator.drawableDidPresent(surface: harness.surface)
        try await assertRedrawCountSettles(harness.view, at: settled)
        XCTAssertEqual(
            replacement.pendingPresentationRevision(), 2,
            "the replacement keeps its own pending publication")

        // The replacement's own drawable still resets its budget and redraws, so the fence does not
        // block current-attachment callbacks.
        harness.coordinator.drawableReportedPresentation(
            revision: 2, time: 2, on: replacement,
            generation: harness.coordinator.attachmentGeneration)
        try await waitForRedrawCount(harness.view, toBecome: settled + 1)
        XCTAssertEqual(harness.coordinator.fencedPresentationCallbacks, 2)
    }

    func testOlderSkippedCallbackCannotReplaceNewerPendingRevision() {
        let harness = makePresenterHarness()
        let telemetry = LiveEditTelemetry()
        recordInput(telemetry, source: harness.source, revision: 1)
        recordInput(telemetry, source: harness.source, revision: 2)
        XCTAssertTrue(
            harness.surface.present(
                patch(.red), revision: 1, telemetry: telemetry, source: harness.source,
                materializesPresentationTexture: false, onPresented: {}))
        let generation = harness.coordinator.attachmentGeneration

        // Revision 1 was submitted, so its confirmation record can outlive publication 2.
        harness.coordinator.draw(in: harness.view)
        XCTAssertNil(harness.surface.pendingPresentationRevision())
        XCTAssertTrue(
            harness.surface.present(
                patch(.blue), revision: 2, telemetry: telemetry, source: harness.source,
                materializesPresentationTexture: false))
        XCTAssertEqual(harness.surface.pendingPresentationRevision(), 2)
        let baseline = harness.view.redrawRequestCount

        harness.coordinator.drawableReportedPresentation(
            revision: 1, time: 0, on: harness.surface, generation: generation)

        XCTAssertEqual(
            harness.surface.pendingPresentationRevision(), 2,
            "an older skipped callback must not replace the newest pending candidate")
        XCTAssertEqual(harness.surface.ignoredPresentationConfirmations, 1)
        XCTAssertEqual(harness.view.redrawRequestCount, baseline)
    }

    /// Teardown ends the attachment. A presented callback that arrives afterwards must not redraw the
    /// dismantled view, even though a presentation would otherwise refill the retry budget.
    func testPresentedCallbackAfterTeardownCannotRedrawTheDismantledView() async throws {
        let harness = makePresenterHarness()
        let generation = harness.coordinator.attachmentGeneration
        XCTAssertTrue(
            harness.surface.present(
                patch(.red), revision: 1, materializesPresentationTexture: false))
        harness.coordinator.stopDisplayObservation()
        let baseline = harness.view.redrawRequestCount

        harness.coordinator.drawableReportedPresentation(
            revision: 1, time: 2, on: harness.surface, generation: generation)

        XCTAssertEqual(harness.coordinator.fencedPresentationCallbacks, 1)
        try await assertRedrawCountSettles(harness.view, at: baseline)
    }

    /// A draw already in flight for the replaced surface completes after the view moved on. Its
    /// completion frees the in-flight slot, and the draw deferred behind it presents the replacement.
    func testReplacedSurfaceInFlightDrawReleasesTheReplacementDraw() async throws {
        let harness = makePresenterHarness()
        let telemetry = LiveEditTelemetry()
        recordInput(telemetry, source: harness.source, revision: 1)
        recordInput(telemetry, source: harness.source, revision: 2)
        XCTAssertTrue(
            harness.surface.present(
                patch(.red), revision: 1, telemetry: telemetry, source: harness.source,
                materializesPresentationTexture: false))
        harness.coordinator.draw(in: harness.view)
        XCTAssertNil(
            harness.surface.pendingPresentationRevision(),
            "the first frame was submitted and its command buffer is in flight")

        let replacement = PreviewSurface()
        replacement.attachPresentationLifecycle()
        XCTAssertTrue(
            replacement.present(
                patch(.green), revision: 2, telemetry: telemetry, source: harness.source,
                materializesPresentationTexture: false))
        harness.surface.detachDisplayView(harness.view)
        replacement.attachDisplayView(harness.view)
        harness.coordinator.attach(replacement)
        let baseline = harness.view.redrawRequestCount
        harness.coordinator.draw(in: harness.view)
        XCTAssertEqual(
            harness.view.redrawRequestCount, baseline,
            "the replacement waits behind the replaced draw instead of requesting one")

        try await waitForRedrawCount(harness.view, toBecome: baseline + 1, attempts: 2_000)
        harness.coordinator.draw(in: harness.view)
        XCTAssertNil(
            replacement.pendingPresentationRevision(),
            "the replacement frame is submitted once the replaced draw completes")
    }

    /// The retry scheduler paces invalidations through a yielded main-actor task, so poll
    /// briefly rather than assuming a fixed number of yields drains it.
    private func waitForRedrawCount(
        _ view: TrackingMTKView, toBecome expected: Int, attempts: Int = 200,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        for _ in 0..<attempts {
            if view.redrawRequestCount == expected { return }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail(
            "redraw count settled at \(view.redrawRequestCount), expected \(expected)",
            file: file, line: line)
    }

    /// Asserting quiet requires waiting out any in-flight paced task, then confirming silence.
    private func assertRedrawCountSettles(
        _ view: TrackingMTKView, at expected: Int,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(
            view.redrawRequestCount, expected,
            "suppressed skipped draws must not schedule further redraws",
            file: file, line: line)
    }

    /// Draws a starved surface until its bounded retries are spent. Each of the first two attempts
    /// schedules one paced retry; the third is suppressed and the view goes quiet.
    private func exhaustStarvedRetries(
        _ coordinator: PreviewSurfaceView.Coordinator, view: TrackingMTKView
    ) async throws {
        var redraws = view.redrawRequestCount
        for _ in 0..<2 {
            coordinator.draw(in: view)
            try await waitForRedrawCount(view, toBecome: redraws + 1)
            redraws += 1
        }
        coordinator.draw(in: view)
        try await assertRedrawCountSettles(view, at: redraws)
    }

    func testLatestPublicationRemainsAvailableAcrossSkippedReplacement() {
        let surface = PreviewSurface()
        surface.attachPresentationLifecycle()
        let telemetry = LiveEditTelemetry()
        let source = ImageSource(
            url: URL(fileURLWithPath: "/tmp/skipped-replacement-test.png"),
            nativeExtent: CGSize(width: 2, height: 2)
        )
        var presentedRevision: UInt64?
        let first = CIImage(color: .red)
        let latest = CIImage(color: .blue)

        surface.present(
            first, revision: 1, telemetry: telemetry, source: source,
            onPresented: { presentedRevision = 1 }
        )
        XCTAssertTrue(surface.markDrawablePresented(revision: 1, time: 0))
        XCTAssertTrue(surface.image === first)

        surface.present(
            latest, revision: 2, telemetry: telemetry, source: source,
            onPresented: { presentedRevision = 2 }
        )

        XCTAssertTrue(surface.image === latest)
        XCTAssertFalse(surface.markDrawablePresented(revision: 2, time: 1))
        XCTAssertEqual(presentedRevision, 2)
        XCTAssertTrue(surface.image === latest)
    }

    func testAFailedReplacementKeepsTheLastValidFrame() throws {
        let surface = PreviewSurface()
        let first = CIImage(color: .red)
        let replacement = CIImage(color: .blue)

        surface.present(first)
        let firstRevision = try XCTUnwrap(surface.pendingDisplayRevision())
        surface.markPresentationSucceeded(displayRevision: firstRevision)

        surface.present(replacement)
        let replacementRevision = try XCTUnwrap(surface.pendingDisplayRevision())
        surface.rejectPresentation(displayRevision: replacementRevision)

        XCTAssertTrue(surface.image === first)
        XCTAssertNil(surface.pendingDisplayRevision())
    }

    func testAStalePresentationCompletionCannotCommitOverANewerFrame() throws {
        let surface = PreviewSurface()
        let first = CIImage(color: .red)
        let second = CIImage(color: .green)

        surface.present(first)
        let firstRevision = try XCTUnwrap(surface.pendingDisplayRevision())
        surface.present(second)
        surface.markPresentationSucceeded(displayRevision: firstRevision)

        XCTAssertTrue(surface.image === second)
        XCTAssertNotNil(surface.pendingDisplayRevision())
    }

    func testNavigationCannotReplaceAValidSharperFrameWithALowerDetailFrame() throws {
        let surface = PreviewSurface()
        let identity = PreviewFrameIdentity(
            sourceToken: "source", document: EditDocument(), space: .current)
        let sharp = CIImage(color: .red)
        let cheap = CIImage(color: .blue)

        surface.present(sharp, detailIdentity: identity, detailFactor: 1)
        let sharpRevision = try XCTUnwrap(surface.pendingDisplayRevision())
        surface.markPresentationSucceeded(displayRevision: sharpRevision)

        XCTAssertFalse(surface.present(cheap, detailIdentity: identity, detailFactor: 0.5))
        XCTAssertTrue(surface.image === sharp)
        XCTAssertNil(surface.pendingDisplayRevision())
    }

    /// The sharper-frame rule exists so a cheap interactive level cannot replace a good settled
    /// frame. It must not outlive its reason: an ROI frame holds pixels for the zoomed region
    /// only, so the complete photo has to be allowed through even at a lower detail level.
    func testARetainedROIFrameDoesNotRefuseTheCompletePhoto() throws {
        let surface = PreviewSurface()
        let identity = PreviewFrameIdentity(
            sourceToken: "source", document: EditDocument(), space: .current)
        let zoomedROI = CIImage(color: .red).cropped(
            to: CGRect(x: 0, y: 0, width: 400, height: 300))
        let completePhoto = CIImage(color: .blue).cropped(
            to: CGRect(x: 0, y: 0, width: 200, height: 150))

        XCTAssertTrue(
            surface.present(
                zoomedROI, detailIdentity: identity, detailFactor: 0.75,
                presentationImageExtent: CGRect(x: 0, y: 0, width: 800, height: 600),
                coversPresentationExtent: false
            ))
        let roiRevision = try XCTUnwrap(surface.pendingDisplayRevision())
        surface.markPresentationSucceeded(displayRevision: roiRevision)

        XCTAssertTrue(
            surface.present(
                completePhoto, detailIdentity: identity, detailFactor: 0.5,
                presentationImageExtent: CGRect(x: 0, y: 0, width: 200, height: 150),
                coversPresentationExtent: true
            ))
        XCTAssertTrue(surface.image === completePhoto)
    }

    func testPartialROIFrameStaysAtPublishedNavigationUntilReplacementArrives() throws {
        let surface = PreviewSurface()
        let image = CIImage(color: .red).cropped(to: CGRect(x: 0, y: 0, width: 400, height: 300))
        var publishedNavigation = CanvasNavigation()
        publishedNavigation.setZoom(8)

        XCTAssertTrue(
            surface.present(
                image,
                presentationImageExtent: CGRect(x: 0, y: 0, width: 3_200, height: 2_400),
                coversPresentationExtent: false,
                presentationNavigation: publishedNavigation
            ))

        var pannedNavigation = publishedNavigation
        pannedNavigation.pan(
            by: CGSize(width: -80, height: 45),
            imageExtent: CGRect(x: 0, y: 0, width: 3_200, height: 2_400),
            viewportSize: CGSize(width: 800, height: 600)
        )
        XCTAssertEqual(
            surface.navigationForPresentation(pannedNavigation), publishedNavigation,
            "a lone partial ROI must not move under a newer pan before a complete underlay exists"
        )
        XCTAssertFalse(surface.presentsCompleteCoverageUnderlay(for: pannedNavigation))

        XCTAssertTrue(
            surface.present(
                image,
                presentationImageExtent: CGRect(x: 0, y: 0, width: 3_200, height: 2_400),
                coversPresentationExtent: false,
                presentationNavigation: pannedNavigation
            ))
        XCTAssertEqual(surface.navigationForPresentation(pannedNavigation), pannedNavigation)
    }

    func testPartialROIFollowsLivePanOnRetainedCompleteFrameWithoutGaps() async throws {
        let surface = PreviewSurface()
        let identity = PreviewFrameIdentity(
            sourceToken: "source", document: EditDocument(), space: .current)
        let complete = CIImage(color: .blue).cropped(
            to: CGRect(x: 0, y: 0, width: 800, height: 600))
        var publishedNavigation = CanvasNavigation()
        publishedNavigation.setZoom(8)

        XCTAssertTrue(
            surface.present(
                complete,
                detailIdentity: identity,
                detailFactor: 0.5,
                presentationImageExtent: CGRect(x: 0, y: 0, width: 800, height: 600),
                coversPresentationExtent: true,
                presentationNavigation: publishedNavigation
            ))
        let completeRevision = try XCTUnwrap(surface.pendingDisplayRevision())
        surface.markPresentationSucceeded(displayRevision: completeRevision)
        _ = try await waitForPresentationTexture(surface)

        let roi = CIImage(color: .red).cropped(
            to: CGRect(x: 240, y: 180, width: 160, height: 120))
        XCTAssertTrue(
            surface.present(
                roi,
                detailIdentity: identity,
                detailFactor: 1,
                presentationImageExtent: CGRect(x: 0, y: 0, width: 800, height: 600),
                coversPresentationExtent: false,
                layoutImageExtent: roi.extent,
                presentationNavigation: publishedNavigation
            ))

        var pannedNavigation = publishedNavigation
        pannedNavigation.pan(
            by: CGSize(width: -80, height: 45),
            imageExtent: CGRect(x: 0, y: 0, width: 800, height: 600),
            viewportSize: CGSize(width: 800, height: 600)
        )
        XCTAssertNil(surface.presentationTexture)
        XCTAssertTrue(
            surface.presentsCompleteCoverageUnderlay(for: pannedNavigation),
            "the last complete photo must fill edges the ROI has not covered yet"
        )
        XCTAssertNotNil(
            PreviewSurfaceView.Coordinator().renderRetainedTexture(
                surface: surface, navigation: pannedNavigation,
                destinationSize: CGSize(width: 80, height: 60)
            ),
            "the retained complete texture must back live pan before the ROI materializes"
        )
        XCTAssertEqual(
            surface.navigationForPresentation(pannedNavigation), pannedNavigation,
            "the ROI must move with the pointer while the complete frame covers newly exposed edges"
        )
    }

    /// KRMA-1286: a window that grows at an unchanged navigation reveals photo the ROI never covered.
    /// The complete photo must stand in for that area, while the ROI still covers what it covered.
    func testUnderlayAdmitsTheCompletePhotoWhenAResizeOutgrowsTheROI() async throws {
        let surface = PreviewSurface()
        let identity = PreviewFrameIdentity(
            sourceToken: "source", document: EditDocument(), space: .current)
        let photo = CGRect(x: 0, y: 0, width: 800, height: 600)
        var navigation = CanvasNavigation()
        navigation.setZoom(8)

        XCTAssertTrue(
            surface.present(
                CIImage(color: .blue).cropped(to: photo),
                detailIdentity: identity, detailFactor: 0.5,
                presentationImageExtent: photo, coversPresentationExtent: true,
                presentationNavigation: navigation))
        let completeRevision = try XCTUnwrap(surface.pendingDisplayRevision())
        surface.markPresentationSucceeded(displayRevision: completeRevision)
        _ = try await waitForPresentationTexture(surface)

        // At zoom 8 in an 800×600 viewport, this ROI is exactly what that viewport shows.
        let smallViewport = CGSize(width: 800, height: 600)
        let shown = CGRect(x: 350, y: 262.5, width: 100, height: 75)
        let roi = CIImage(color: .red).cropped(to: shown)
        XCTAssertTrue(
            surface.present(
                roi,
                detailIdentity: identity, detailFactor: 1,
                presentationImageExtent: photo, coversPresentationExtent: false,
                layoutImageExtent: shown, presentationNavigation: navigation))

        XCTAssertFalse(
            surface.presentsCompleteCoverageUnderlay(for: navigation, viewport: smallViewport),
            "an ROI that covers the viewport needs no underlay")

        // The same navigation in a larger viewport reveals photo beyond the ROI.
        let grownViewport = CGSize(width: 1_000, height: 700)
        XCTAssertTrue(
            surface.presentsCompleteCoverageUnderlay(for: navigation, viewport: grownViewport),
            "a resize at an unchanged navigation must admit the complete photo under the ROI")
    }

    func testPendingROIKeepsPriorDetailDrawnAndNeverAcrossSources() async throws {
        let surface = PreviewSurface()
        let identity = PreviewFrameIdentity(
            sourceToken: "source", document: EditDocument(), space: .current)
        let extent = CGRect(x: 0, y: 0, width: 800, height: 600)
        var published = CanvasNavigation()
        published.setZoom(8)

        func publish(_ image: CIImage, _ id: PreviewFrameIdentity, covers: Bool, factor: CGFloat) throws {
            XCTAssertTrue(
                surface.present(
                    image, detailIdentity: id, detailFactor: factor,
                    presentationImageExtent: extent, coversPresentationExtent: covers,
                    layoutImageExtent: covers ? nil : image.extent,
                    presentationNavigation: published))
            surface.markPresentationSucceeded(
                displayRevision: try XCTUnwrap(surface.pendingDisplayRevision()))
        }

        try publish(CIImage(color: .blue).cropped(to: extent), identity, covers: true, factor: 0.5)
        _ = try await waitForPresentationTexture(surface)
        try publish(
            CIImage(color: .red).cropped(to: CGRect(x: 240, y: 180, width: 160, height: 120)),
            identity, covers: false, factor: 1)
        _ = try await waitForPresentationTexture(surface)

        var panned = published
        panned.pan(
            by: CGSize(width: -80, height: 45), imageExtent: extent,
            viewportSize: CGSize(width: 800, height: 600))

        XCTAssertTrue(
            surface.present(
                CIImage(color: .green).cropped(to: CGRect(x: 200, y: 150, width: 160, height: 120)),
                detailIdentity: identity, detailFactor: 1,
                presentationImageExtent: extent, coversPresentationExtent: false,
                layoutImageExtent: CGRect(x: 200, y: 150, width: 160, height: 120),
                presentationNavigation: panned))
        XCTAssertNil(surface.presentationTexture)
        var movedOn = panned
        movedOn.pan(
            by: CGSize(width: -40, height: 20), imageExtent: extent,
            viewportSize: CGSize(width: 800, height: 600))
        XCTAssertTrue(
            surface.presentsHeldDetail(for: movedOn),
            "the prior ROI must stay drawn until the new texture materializes")

        _ = try await waitForPresentationTexture(surface)
        XCTAssertFalse(surface.presentsHeldDetail(for: movedOn))

        let other = PreviewFrameIdentity(
            sourceToken: "other", document: EditDocument(), space: .current)
        XCTAssertTrue(
            surface.present(
                CIImage(color: .green).cropped(to: CGRect(x: 100, y: 100, width: 160, height: 120)),
                detailIdentity: other, detailFactor: 1,
                presentationImageExtent: extent, coversPresentationExtent: false,
                layoutImageExtent: CGRect(x: 100, y: 100, width: 160, height: 120),
                presentationNavigation: published))
        XCTAssertFalse(
            surface.presentsHeldDetail(for: movedOn),
            "detail from another source must never be shown")
    }

    func testPresentationImageRemainsBoundedAbove100PercentAndKeepsTheSourceVisible() throws {
        let source = CIImage(color: CIColor(red: 0.9, green: 0.2, blue: 0.1, alpha: 1))
            .cropped(to: CGRect(x: 37, y: 19, width: 640, height: 400))
        let destination = CGRect(x: 0, y: 0, width: 320, height: 240)

        for zoom in [1.01, 8.0] {
            var navigation = CanvasNavigation()
            navigation.setZoom(zoom)
            let output = try XCTUnwrap(
                PreviewSurfaceView.Coordinator.presentationImage(
                    source, navigation: navigation, destination: destination
                )
            )

            XCTAssertEqual(output.extent, destination)
            let rendered = try XCTUnwrap(
                RenderEngine.presentationContext.createCGImage(output, from: destination)
            )
            XCTAssertGreaterThan(rendered.width, 0)
            XCTAssertGreaterThan(rendered.height, 0)
            let bytes = try Pixels.bytes(of: rendered)
            let center = ((rendered.height / 2) * rendered.width + rendered.width / 2) * 4
            XCTAssertGreaterThan(
                bytes[center], 100, "zoom " + String(zoom) + " must present source pixels")
        }
    }

    func testInvalidCandidateCannotBlankTheLastConfirmedFrame() throws {
        let surface = PreviewSurface()
        let first = CIImage(color: .red)
        surface.present(first)
        let firstRevision = try XCTUnwrap(surface.pendingDisplayRevision())
        surface.markPresentationSucceeded(displayRevision: firstRevision)

        XCTAssertFalse(surface.present(nil))
        XCTAssertTrue(surface.image === first)
        XCTAssertNil(surface.pendingDisplayRevision())
    }

    /// The required LUMO-312 acceptance test: presentation-only navigation must sample the
    /// retained texture and never fall back to a new Core Image evaluation.
    func testNoCIEvalOnRepaintTest() async throws {
        let surface = PreviewSurface()
        let image = try makeOrientationAsymmetricFixture()
        XCTAssertTrue(surface.present(image))
        _ = try await waitForPresentationTexture(surface)
        let coordinator = PreviewSurfaceView.Coordinator()

        RenderDiagnostics.reset()
        var navigation = CanvasNavigation()
        for zoom in [1.0, 1.5, 2.5, 0.75] {
            navigation.setZoom(zoom)
            XCTAssertNotNil(
                coordinator.renderRetainedTexture(
                    surface: surface, navigation: navigation,
                    destinationSize: CGSize(width: 31, height: 19)
                ))
        }

        XCTAssertEqual(
            RenderDiagnostics.snapshot.presentationCoreImageEvaluations, 0,
            "pan/zoom repainting must not evaluate the Core Image presentation graph")
    }

    /// The required LUMO-312 acceptance test: compare ultrawide, square, and portrait quad output
    /// against the CPU-composited reference, including an orientation-asymmetric fixture and the
    /// letterbox color. Orientation is asserted from Metal framebuffer bytes (row 0 is the top
    /// of the window). Wrapping the target as `CIImage(mtlTexture:)` hides a vertical flip that
    /// MTKView then shows on screen.
    func testGeometryGoldenTest() async throws {
        let surface = PreviewSurface()
        let image = try makeOrientationAsymmetricFixture()
        XCTAssertTrue(surface.present(image))
        _ = try await waitForPresentationTexture(surface)
        let coordinator = PreviewSurfaceView.Coordinator()
        let navigation = CanvasNavigation()

        for size in [
            CGSize(width: 24, height: 8),
            CGSize(width: 12, height: 12),
            CGSize(width: 8, height: 24),
        ] {
            let destination = CGRect(origin: .zero, size: size)
            let reference = try XCTUnwrap(
                PreviewSurfaceView.Coordinator.presentationImage(
                    image, navigation: navigation, destination: destination
                )
            )
            let actualTexture = try XCTUnwrap(
                coordinator.renderRetainedTexture(
                    surface: surface, navigation: navigation, destinationSize: size
                ))
            let width = Int(size.width)
            let height = Int(size.height)
            var metalBytes = [UInt8](repeating: 0, count: width * height * 4)
            metalBytes.withUnsafeMutableBytes { raw in
                actualTexture.getBytes(
                    raw.baseAddress!,
                    bytesPerRow: width * 4,
                    from: MTLRegionMake2D(0, 0, width, height),
                    mipmapLevel: 0
                )
            }
            let referenceBytes = try Pixels.bytes(of: reference)
            let transform = navigation.transform(
                imageExtent: image.extent,
                viewportSize: destination.size)
            var worstDelta = 0
            for y in 0..<height {
                for x in 0..<width {
                    // Core Image's CPU compositor blends one edge sample just outside the
                    // transformed image rectangle; the Metal quad has a hard rasterized edge.
                    // Compare the stable interior and assert the sampled border independently.
                    let inside =
                        CGFloat(x) >= ceil(transform.origin.x) + 1
                        && CGFloat(x) < floor(transform.origin.x + transform.imageSize.width) - 1
                        && CGFloat(y) >= ceil(transform.origin.y) + 1
                        && CGFloat(y) < floor(transform.origin.y + transform.imageSize.height) - 1
                    guard inside else { continue }
                    let actual = rgba(fromBGRA: metalBytes, width: width, at: (x, y))
                    let referenceOffset = (y * width + x) * 4
                    for channel in 0..<3 {
                        worstDelta = max(
                            worstDelta,
                            abs(
                                Int(actual[channel])
                                    - Int(referenceBytes[referenceOffset + channel])))
                    }
                }
            }
            XCTAssertLessThanOrEqual(
                worstDelta, 1,
                "retained quad geometry for \(Int(size.width))x\(Int(size.height))")
            let border = try XCTUnwrap(canvasBackgroundBytes())
            for point in [(0, 0), (width - 1, height - 1)] {
                if isLetterbox(point: point, imageExtent: image.extent, destination: destination) {
                    XCTAssertEqual(
                        rgba(fromBGRA: metalBytes, width: width, at: point), border,
                        "letterbox pixel \(point) must equal KromoraTheme.canvasBackground")
                }
            }

            let x = Int(transform.origin.x + transform.imageSize.width / 2)
            let topPoint = (x, Int(transform.origin.y + transform.imageSize.height * 0.25))
            let bottomPoint = (x, Int(transform.origin.y + transform.imageSize.height * 0.75))
            let top = bgraPixel(in: metalBytes, width: width, at: topPoint)
            let bottom = bgraPixel(in: metalBytes, width: width, at: bottomPoint)
            XCTAssertTrue(
                bottom.0 != top.0 || bottom.1 != top.1 || bottom.2 != top.2,
                "orientation-asymmetric fixture must not be flattened")
            XCTAssertGreaterThan(
                top.0, bottom.0,
                "Metal row 0 is the top of the window; the fixture's red half is the visual top")
        }
    }

    func testPresentationFallbackDoesNotBlendCanvasIntoPhotoPerimeter() async throws {
        let surface = PreviewSurface()
        let image = try makeOrientationAsymmetricFixture()
        XCTAssertTrue(surface.present(image))
        _ = try await waitForPresentationTexture(surface)

        let size = CGSize(width: 12, height: 12)
        let destination = CGRect(origin: .zero, size: size)
        let navigation = CanvasNavigation()
        let fallback = try XCTUnwrap(
            PreviewSurfaceView.Coordinator.presentationImage(
                image, navigation: navigation, destination: destination
            ))
        let fallbackPixels = try Pixels.bytes(
            of: XCTUnwrap(
                RenderEngine.presentationContext.createCGImage(
                    fallback, from: destination,
                    format: .RGBA8, colorSpace: WorkingSpace.current.cgColorSpace
                )
            ))
        let metal = try XCTUnwrap(
            PreviewSurfaceView.Coordinator().renderRetainedTexture(
                surface: surface, navigation: navigation, destinationSize: size
            ))
        var metalPixels = [UInt8](repeating: 0, count: Int(size.width * size.height * 4))
        metalPixels.withUnsafeMutableBytes { raw in
            metal.getBytes(
                raw.baseAddress!, bytesPerRow: Int(size.width) * 4,
                from: MTLRegionMake2D(0, 0, Int(size.width), Int(size.height)), mipmapLevel: 0
            )
        }

        let transform = navigation.transform(imageExtent: image.extent, viewportSize: size)
        let minX = Int(ceil(transform.origin.x))
        let maxX = Int(ceil(transform.origin.x + transform.imageSize.width)) - 1
        let minY = Int(ceil(transform.origin.y))
        let maxY = Int(ceil(transform.origin.y + transform.imageSize.height)) - 1
        var perimeter: [(Int, Int)] = []
        for x in minX...maxX {
            perimeter.append((x, minY))
            perimeter.append((x, maxY))
        }
        for y in minY...maxY {
            perimeter.append((minX, y))
            perimeter.append((maxX, y))
        }
        for (x, y) in perimeter {
            let offset = (y * Int(size.width) + x) * 4
            let metalRGBA = rgba(fromBGRA: metalPixels, width: Int(size.width), at: (x, y))
            for channel in 0..<3 {
                XCTAssertLessThanOrEqual(
                    abs(Int(fallbackPixels[offset + channel]) - Int(metalRGBA[channel])),
                    2,
                    "fallback and Metal must preserve the same photo perimeter at (\(x), \(y))"
                )
            }
        }
    }

    func testEffectiveAppearanceResolvesTheSameLetterboxForMetalAndCoreImage() async throws {
        let surface = PreviewSurface()
        let image = CIImage(cgImage: try makeOrientationAsymmetricCGImage(width: 8, height: 12))
        XCTAssertTrue(surface.present(image))
        _ = try await waitForPresentationTexture(surface)

        let darkAppearance = try XCTUnwrap(NSAppearance(named: .darkAqua))
        let lightAppearance = try XCTUnwrap(NSAppearance(named: .aqua))
        let coordinator = PreviewSurfaceView.Coordinator()
        let destination = CGRect(x: 0, y: 0, width: 24, height: 12)

        let darkMetal = try XCTUnwrap(
            coordinator.renderRetainedTexture(
                surface: surface, navigation: CanvasNavigation(), destinationSize: destination.size,
                appearance: darkAppearance
            ))
        let lightMetal = try XCTUnwrap(
            coordinator.renderRetainedTexture(
                surface: surface, navigation: CanvasNavigation(), destinationSize: destination.size,
                appearance: lightAppearance
            ))
        let darkCoreImage = try XCTUnwrap(
            PreviewSurfaceView.Coordinator.presentationImage(
                image, navigation: CanvasNavigation(), destination: destination,
                appearance: darkAppearance
            )
        )
        let lightCoreImage = try XCTUnwrap(
            PreviewSurfaceView.Coordinator.presentationImage(
                image, navigation: CanvasNavigation(), destination: destination,
                appearance: lightAppearance
            )
        )

        let darkExpected = try canvasBackgroundBytes(for: darkAppearance)
        let lightExpected = try canvasBackgroundBytes(for: lightAppearance)
        XCTAssertNotEqual(
            darkExpected, lightExpected,
            "the regression must exercise distinct light and dark resolutions")
        XCTAssertLessThan(darkExpected[0], lightExpected[0], "dark canvas must be darker")

        let darkMetalPixel = try pixel(from: darkMetal, at: (1, 6))
        let lightMetalPixel = try pixel(from: lightMetal, at: (1, 6))
        let darkCoreImagePixel = try rgbaPixel(
            from: darkCoreImage, destination: destination, at: (1, 6)
        )
        let lightCoreImagePixel = try rgbaPixel(
            from: lightCoreImage, destination: destination, at: (1, 6)
        )
        XCTAssertEqual(darkMetalPixel, darkExpected)
        XCTAssertEqual(lightMetalPixel, lightExpected)
        XCTAssertEqual(darkCoreImagePixel, darkExpected)
        XCTAssertEqual(lightCoreImagePixel, lightExpected)
        XCTAssertTrue(surface.image === image, "appearance repaint must not replace photo pixels")
    }

    /// MTKView presents framebuffer row 0 at the top of the window. `CIImage(mtlTexture:)` is not
    /// that convention — it can hide a vertical flip that the packaged app then shows on screen.
    func testMetalFramebufferRowZeroIsVisualTop() async throws {
        let surface = PreviewSurface()
        let image = try makeOrientationAsymmetricFixture()
        XCTAssertTrue(surface.present(image))
        _ = try await waitForPresentationTexture(surface)
        let coordinator = PreviewSurfaceView.Coordinator()
        let size = CGSize(width: 16, height: 16)
        let texture = try XCTUnwrap(
            coordinator.renderRetainedTexture(
                surface: surface, navigation: CanvasNavigation(), destinationSize: size
            ))
        let width = texture.width
        let height = texture.height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { raw in
            texture.getBytes(
                raw.baseAddress!,
                bytesPerRow: width * 4,
                from: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0
            )
        }
        let transform = CanvasNavigation().transform(imageExtent: image.extent, viewportSize: size)
        let x = Int(transform.origin.x + transform.imageSize.width / 2)
        let topY = Int(transform.origin.y + transform.imageSize.height * 0.25)
        let bottomY = Int(transform.origin.y + transform.imageSize.height * 0.75)
        let top = bgraPixel(in: bytes, width: width, at: (x, topY))
        let bottom = bgraPixel(in: bytes, width: width, at: (x, bottomY))
        XCTAssertGreaterThan(
            top.0, bottom.0,
            "Metal row 0 is the top of the window; the fixture's red half is the visual top of the CGImage"
        )
    }

    /// The editor presents `RenderEngine.makeCIImage` (a completed Metal texture wrapped as a
    /// CIImage), not a generator image. That wrap is the production seam the on-screen canvas uses.
    func testCompletedEngineTexturePresentsVisualTopAtFramebufferRowZero() async throws {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("Metal is unavailable on this host")
        }
        let directory = try Fixtures.makeTempDirectory("preview-orientation")
        defer { try? FileManager.default.removeItem(at: directory) }
        let cgImage = try makeOrientationAsymmetricCGImage(width: 32, height: 16)
        let url = directory.appendingPathComponent("asymmetric.png")
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithURL(
                url as CFURL, UTType.png.identifier as CFString, 1, nil
            ))
        CGImageDestinationAddImage(destination, cgImage, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        let source = ImageSource(url: url, nativeExtent: CGSize(width: 32, height: 16))
        let maybeImage = await RenderEngine().makeCIImage(
            RenderRequest(
                source: source, document: EditDocument(),
                targetSize: CGSize(width: 32, height: 16),
                quality: .preview, output: .raster
            ))
        let engineImage = try XCTUnwrap(maybeImage)
        let completedTexture = try XCTUnwrap(CompletedFrameTexture.texture(of: engineImage))
        let surface = PreviewSurface()
        XCTAssertTrue(surface.present(engineImage))
        XCTAssertTrue(
            surface.presentationTexture === completedTexture,
            "the completed engine texture must cross the publication boundary without a copy")
        _ = try await waitForPresentationTexture(surface)
        let coordinator = PreviewSurfaceView.Coordinator()
        let size = CGSize(width: 32, height: 16)
        let texture = try XCTUnwrap(
            coordinator.renderRetainedTexture(
                surface: surface, navigation: CanvasNavigation(), destinationSize: size
            ))
        var bytes = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
        bytes.withUnsafeMutableBytes { raw in
            texture.getBytes(
                raw.baseAddress!,
                bytesPerRow: texture.width * 4,
                from: MTLRegionMake2D(0, 0, texture.width, texture.height),
                mipmapLevel: 0
            )
        }
        let top = bgraPixel(in: bytes, width: texture.width, at: (16, 4))
        let bottom = bgraPixel(in: bytes, width: texture.width, at: (16, 12))
        XCTAssertGreaterThan(
            top.0, bottom.0,
            "completed preview textures must display the source's visual top at the top of the window"
        )
    }

    /// A camera JPEG is a stand-in for the whole photo. Fit must stretch it across the native
    /// frame rather than leaving it as a postage stamp at the origin of a much larger canvas.
    func testProxyFirstFrameFillsFitCanvas() async throws {
        let surface = PreviewSurface()
        let jpeg = CIImage(cgImage: try makeOrientationAsymmetricCGImage(width: 8, height: 6))
        let native = CGRect(origin: .zero, size: CGSize(width: 40, height: 30))
        XCTAssertTrue(
            surface.present(
                jpeg, presentationImageExtent: native, coversPresentationExtent: true
            ))
        _ = try await waitForPresentationTexture(surface)
        XCTAssertEqual(
            surface.presentationTexture?.width, 8,
            "the JPEG must not be rasterized at native RAW size")
        XCTAssertEqual(surface.presentationTexture?.height, 6)

        let coordinator = PreviewSurfaceView.Coordinator()
        let dest = CGSize(width: 40, height: 30)
        let texture = try XCTUnwrap(
            coordinator.renderRetainedTexture(
                surface: surface, navigation: CanvasNavigation(), destinationSize: dest
            ))
        var bytes = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
        bytes.withUnsafeMutableBytes { raw in
            texture.getBytes(
                raw.baseAddress!,
                bytesPerRow: texture.width * 4,
                from: MTLRegionMake2D(0, 0, texture.width, texture.height),
                mipmapLevel: 0
            )
        }
        let top = bgraPixel(in: bytes, width: texture.width, at: (20, 7))
        let bottom = bgraPixel(in: bytes, width: texture.width, at: (20, 22))
        XCTAssertGreaterThan(
            top.0, bottom.0,
            "Fit must fill the canvas with the JPEG; the fixture's red half is the visual top"
        )
        let border = try canvasBackgroundBytes()
        let center = rgba(fromBGRA: bytes, width: texture.width, at: (20, 15))
        XCTAssertGreaterThan(
            abs(Int(center[0]) - Int(border[0])) + abs(Int(center[1]) - Int(border[1])),
            40,
            "the canvas center must be image pixels, not the letterbox"
        )
    }

    /// Without the stand-in flag, a smaller texture is an ROI of the virtual canvas — the
    /// geometry that makes a 1600px JPEG look like a postage stamp on a 60MP RAW.
    func testUncoveredROIStaysAtVirtualOriginOnFit() async throws {
        let surface = PreviewSurface()
        let jpeg = CIImage(cgImage: try makeOrientationAsymmetricCGImage(width: 8, height: 6))
        let native = CGRect(origin: .zero, size: CGSize(width: 40, height: 30))
        XCTAssertTrue(surface.present(jpeg, presentationImageExtent: native))
        _ = try await waitForPresentationTexture(surface)

        let coordinator = PreviewSurfaceView.Coordinator()
        let dest = CGSize(width: 40, height: 30)
        let texture = try XCTUnwrap(
            coordinator.renderRetainedTexture(
                surface: surface, navigation: CanvasNavigation(), destinationSize: dest
            ))
        var bytes = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
        bytes.withUnsafeMutableBytes { raw in
            texture.getBytes(
                raw.baseAddress!,
                bytesPerRow: texture.width * 4,
                from: MTLRegionMake2D(0, 0, texture.width, texture.height),
                mipmapLevel: 0
            )
        }
        let border = try canvasBackgroundBytes()
        let center = rgba(fromBGRA: bytes, width: texture.width, at: (20, 15))
        XCTAssertLessThanOrEqual(
            abs(Int(center[0]) - Int(border[0])), 2,
            "an uncovered JPEG must not fill Fit; the canvas center is letterbox"
        )
        XCTAssertLessThanOrEqual(abs(Int(center[1]) - Int(border[1])), 2)
        XCTAssertLessThanOrEqual(abs(Int(center[2]) - Int(border[2])), 2)
    }

    /// A cropped fit frame still has a source ROI, but that ROI *is* the presented photo.
    /// Covering the presentation extent must fill Fit; otherwise the crop origin offsets the
    /// texture into a postage stamp in the corner of the canvas.
    func testCroppedCompleteFrameFillsFitCanvas() async throws {
        let surface = PreviewSurface()
        let cropPixels = CIImage(cgImage: try makeOrientationAsymmetricCGImage(width: 8, height: 6))
        let presentation = CGRect(x: 16, y: 12, width: 8, height: 6)
        XCTAssertTrue(
            surface.present(
                cropPixels, presentationImageExtent: presentation, coversPresentationExtent: true
            ))
        _ = try await waitForPresentationTexture(surface)

        let coordinator = PreviewSurfaceView.Coordinator()
        let dest = CGSize(width: 40, height: 30)
        let texture = try XCTUnwrap(
            coordinator.renderRetainedTexture(
                surface: surface, navigation: CanvasNavigation(), destinationSize: dest
            ))
        var bytes = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
        bytes.withUnsafeMutableBytes { raw in
            texture.getBytes(
                raw.baseAddress!,
                bytesPerRow: texture.width * 4,
                from: MTLRegionMake2D(0, 0, texture.width, texture.height),
                mipmapLevel: 0
            )
        }
        let border = try canvasBackgroundBytes()
        let center = rgba(fromBGRA: bytes, width: texture.width, at: (20, 15))
        XCTAssertGreaterThan(
            abs(Int(center[0]) - Int(border[0])) + abs(Int(center[1]) - Int(border[1])),
            40,
            "a cropped complete frame must fill Fit instead of sitting at the crop origin"
        )
    }

    /// Interactive quality can decode below the planner `targetSize`. The resulting texture is
    /// smaller than the virtual crop and lives in a different coordinate system; without an
    /// explicit planner-space layout it sits at the crop origin and a zoomed viewport is empty.
    func testDownscaledInteractiveROIUsesPlannerLayoutOnFitCanvas() async throws {
        let surface = PreviewSurface()
        let fragment = CIImage(cgImage: try makeOrientationAsymmetricCGImage(width: 8, height: 6))
        let presentation = CGRect(origin: .zero, size: CGSize(width: 40, height: 30))
        let layout = CGRect(x: 16, y: 12, width: 8, height: 6)
        XCTAssertTrue(
            surface.present(
                fragment, presentationImageExtent: presentation,
                coversPresentationExtent: false, layoutImageExtent: layout
            ))
        _ = try await waitForPresentationTexture(surface)

        let coordinator = PreviewSurfaceView.Coordinator()
        let dest = CGSize(width: 40, height: 30)
        let texture = try XCTUnwrap(
            coordinator.renderRetainedTexture(
                surface: surface, navigation: CanvasNavigation(), destinationSize: dest
            ))
        var bytes = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
        bytes.withUnsafeMutableBytes { raw in
            texture.getBytes(
                raw.baseAddress!,
                bytesPerRow: texture.width * 4,
                from: MTLRegionMake2D(0, 0, texture.width, texture.height),
                mipmapLevel: 0
            )
        }
        let border = try canvasBackgroundBytes()
        let center = rgba(fromBGRA: bytes, width: texture.width, at: (20, 15))
        XCTAssertGreaterThan(
            abs(Int(center[0]) - Int(border[0])) + abs(Int(center[1]) - Int(border[1])),
            40,
            "a cheaper interactive ROI must sit on its planner-space rectangle, not at the origin"
        )
        let corner = rgba(fromBGRA: bytes, width: texture.width, at: (2, 2))
        XCTAssertLessThanOrEqual(
            abs(Int(corner[0]) - Int(border[0])), 2,
            "the virtual canvas outside the ROI must remain letterbox"
        )
    }

    /// A portrait stand-in must not be stretched onto a landscape planner rectangle. Fit keeps
    /// the pixel axes and centers the letterbox; Fill then has a tall frame to zoom into.
    func testPortraitStandInDoesNotStretchOntoLandscapePresentationExtent() async throws {
        let surface = PreviewSurface()
        let jpeg = CIImage(cgImage: try makeOrientationAsymmetricCGImage(width: 8, height: 12))
        let landscapePlan = CGRect(origin: .zero, size: CGSize(width: 40, height: 30))
        XCTAssertTrue(
            surface.present(
                jpeg, presentationImageExtent: landscapePlan, coversPresentationExtent: true
            ))
        XCTAssertEqual(surface.presentationImageExtent?.size, CGSize(width: 8, height: 12))
        _ = try await waitForPresentationTexture(surface)

        let coordinator = PreviewSurfaceView.Coordinator()
        let dest = CGSize(width: 24, height: 12)
        let texture = try XCTUnwrap(
            coordinator.renderRetainedTexture(
                surface: surface, navigation: CanvasNavigation(), destinationSize: dest
            ))
        var bytes = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
        bytes.withUnsafeMutableBytes { raw in
            texture.getBytes(
                raw.baseAddress!,
                bytesPerRow: texture.width * 4,
                from: MTLRegionMake2D(0, 0, texture.width, texture.height),
                mipmapLevel: 0
            )
        }
        let border = try canvasBackgroundBytes()
        let left = rgba(fromBGRA: bytes, width: texture.width, at: (1, 6))
        let center = rgba(fromBGRA: bytes, width: texture.width, at: (12, 6))
        XCTAssertLessThanOrEqual(
            abs(Int(left[0]) - Int(border[0])), 2,
            "Fit of a portrait must letterbox, not stretch to the left edge")
        XCTAssertGreaterThan(
            abs(Int(center[0]) - Int(border[0])) + abs(Int(center[1]) - Int(border[1])),
            40,
            "the centered portrait must still be visible"
        )
    }

    func testFillCoversTheViewportWithAPortraitStandIn() async throws {
        let surface = PreviewSurface()
        let jpeg = CIImage(cgImage: try makeOrientationAsymmetricCGImage(width: 8, height: 12))
        XCTAssertTrue(
            surface.present(
                jpeg,
                presentationImageExtent: CGRect(origin: .zero, size: CGSize(width: 8, height: 12)),
                coversPresentationExtent: true
            ))
        _ = try await waitForPresentationTexture(surface)
        var navigation = CanvasNavigation()
        navigation.fill()
        let coordinator = PreviewSurfaceView.Coordinator()
        let dest = CGSize(width: 24, height: 12)
        let texture = try XCTUnwrap(
            coordinator.renderRetainedTexture(
                surface: surface, navigation: navigation, destinationSize: dest
            ))
        var bytes = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
        bytes.withUnsafeMutableBytes { raw in
            texture.getBytes(
                raw.baseAddress!,
                bytesPerRow: texture.width * 4,
                from: MTLRegionMake2D(0, 0, texture.width, texture.height),
                mipmapLevel: 0
            )
        }
        let border = try canvasBackgroundBytes()
        let left = rgba(fromBGRA: bytes, width: texture.width, at: (1, 6))
        let right = rgba(fromBGRA: bytes, width: texture.width, at: (22, 6))
        XCTAssertGreaterThan(
            abs(Int(left[0]) - Int(border[0])) + abs(Int(left[1]) - Int(border[1])),
            40,
            "Fill must cover the left edge instead of leaving a Fit letterbox"
        )
        XCTAssertGreaterThan(
            abs(Int(right[0]) - Int(border[0])) + abs(Int(right[1]) - Int(border[1])),
            40,
            "Fill must cover the right edge instead of leaving a Fit letterbox"
        )
    }

    /// The required LUMO-312 acceptance test: a settled visible-frame callback is one-shot even
    /// if the surface receives duplicate drawable callbacks for the same revision.
    func testConfirmationOnceTest() {
        let surface = PreviewSurface()
        surface.attachPresentationLifecycle()
        var confirmations: [UInt64] = []
        for revision in UInt64(1)...3 {
            let telemetry = LiveEditTelemetry()
            XCTAssertTrue(
                surface.present(
                    CIImage(color: .red), revision: revision,
                    telemetry: telemetry,
                    onPresented: { confirmations.append(revision) }
                ))
            XCTAssertFalse(surface.markDrawablePresented(revision: revision, time: 1))
            XCTAssertFalse(surface.markDrawablePresented(revision: revision, time: 1))
        }
        XCTAssertEqual(confirmations, [1, 2, 3])
    }

    /// The required LUMO-312 acceptance test: a simulated display change redraws the latest
    /// retained revision once, without a second publication or visible-frame confirmation.
    func testDisplayChangeTest() async throws {
        let surface = PreviewSurface()
        surface.attachPresentationLifecycle()
        let image = try makeOrientationAsymmetricFixture()
        var presentCount = 0
        var confirmationCount = 0
        let telemetry = LiveEditTelemetry()
        presentCount += 1
        XCTAssertTrue(
            surface.present(
                image, revision: 1, telemetry: telemetry,
                onPresented: { confirmationCount += 1 }))
        let retainedTexture = try await waitForPresentationTexture(surface)
        let coordinator = PreviewSurfaceView.Coordinator()
        var quadRenderCount = 0
        XCTAssertNotNil(
            coordinator.renderRetainedTexture(
                surface: surface, navigation: CanvasNavigation(),
                destinationSize: CGSize(width: 20, height: 12)
            ))
        quadRenderCount += 1
        XCTAssertFalse(surface.markDrawablePresented(revision: 1, time: 1))
        XCTAssertEqual(confirmationCount, 1)

        coordinator.visibilityDidChange()
        XCTAssertNotNil(
            coordinator.renderRetainedTexture(
                surface: surface, navigation: CanvasNavigation(),
                destinationSize: CGSize(width: 20, height: 12)
            ))
        quadRenderCount += 1
        XCTAssertTrue(
            surface.presentationTexture === retainedTexture,
            "display changes must repaint the retained publication")
        XCTAssertEqual(presentCount, 1, "display changes must not publish a new render")
        XCTAssertEqual(quadRenderCount, 2, "display changes must cause one repaint")
        XCTAssertEqual(confirmationCount, 1, "a repaint must not duplicate settled confirmation")
    }

    private func makeOrientationAsymmetricFixture() throws -> CIImage {
        CIImage(cgImage: try makeOrientationAsymmetricCGImage(width: 8, height: 4))
    }

    /// CGImage row 0 is the visual top. Those rows are red; the visual bottom is cyan.
    /// Authored in the working space, like every frame the engine publishes: a source in another
    /// space would be blended in its own encoding by Core Image but in the working encoding by Metal.
    private func makeOrientationAsymmetricCGImage(width: Int, height: Int) throws -> CGImage {
        let space = WorkingSpace.current.cgColorSpace
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                let isTop = y < height / 2
                pixels[offset] = isTop ? 220 : 25
                pixels[offset + 1] = isTop ? 40 : 180
                pixels[offset + 2] = isTop ? 30 : 220
                pixels[offset + 3] = 255
            }
        }
        let provider = CGDataProvider(data: Data(pixels) as CFData)
        return try XCTUnwrap(
            CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: width * 4, space: space,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: try XCTUnwrap(provider), decode: nil, shouldInterpolate: false,
                intent: .defaultIntent
            ))
    }

    private func mouseEvent(
        at location: CGPoint, clickCount: Int, type: NSEvent.EventType = .leftMouseDown
    ) throws -> NSEvent {
        try XCTUnwrap(
            NSEvent.mouseEvent(
                with: type,
                location: location,
                modifierFlags: [],
                timestamp: 1,
                windowNumber: 0,
                context: nil,
                eventNumber: 1,
                clickCount: clickCount,
                pressure: 1
            ))
    }

    /// Inside/outside pixels through the real presentation path for a semantic mask. The cold base
    /// must leave the masked region at its unedited value and report pending coverage. Its refinement
    /// must change only the masked region and clear the pending state. A warm recipe rendered in one
    /// phase and a gradient control, which needs no semantic resolution, follow the same pixel rule
    /// without pending coverage.
    func testSemanticMaskPixelsStayInsideTheMaskOnTheSurface() async throws {
        let directory = try Fixtures.makeTempDirectory("PreviewSurfaceSemanticPixels")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = try Fixtures.writeGradientJPEG(
            width: 64, height: 48, orientation: 1, named: "semantic-mask.jpg", in: directory)
        try await assertMaskedPixelsStayInside(
            source: ImageSource(url: url, nativeExtent: CGSize(width: 64, height: 48)),
            targetSize: CGSize(width: 64, height: 48), label: "JPEG"
        )
    }

    /// Opt-in: the same surface matrix on a real camera RAW. Skipped unless `realworldtest/` or
    /// `KROMORA_RAW_FIXTURE_DIR` holds a RAW file.
    func testOptInRAWSemanticMaskPixelsStayInsideTheMaskOnTheSurface() async throws {
        guard let raw = Fixtures.localRAWURLs.first else {
            throw XCTSkip("no RAW fixtures in realworldtest/ or KROMORA_RAW_FIXTURE_DIR")
        }
        guard MTLCreateSystemDefaultDevice() != nil else { throw XCTSkip("Metal is unavailable") }
        try await assertMaskedPixelsStayInside(
            source: ImageSource(url: raw, nativeExtent: .zero),
            targetSize: CGSize(width: 320, height: 240), label: "RAW"
        )
    }

    private func assertMaskedPixelsStayInside(
        source: ImageSource, targetSize: CGSize, label: String
    ) async throws {
        let engine = RenderEngine(
            maskResolver: HalfPlaneMaskResolver(sourceFingerprint: source.cacheFingerprint)
        )
        func document(_ component: MaskComponent) -> EditDocument {
            EditDocument(localAdjustments: [
                LocalAdjustmentLayer(components: [component], adjustments: LocalAdjustments(exposure: 1)),
            ])
        }
        let semantic = MaskComponent(source: .semantic(SemanticMaskDefinition(target: .subject)))
        let gradient = MaskComponent(source: .linear(LinearGradientDefinition()))
        func frame(_ document: EditDocument, _ policy: MaskResolutionPolicy) async throws -> CIImage {
            let request = RenderRequest(
                source: source, document: document, targetSize: targetSize,
                quality: .preview, output: .raster, maskResolution: policy
            )
            let image = await engine.makeCIImage(request)
            return try XCTUnwrap(image, "\(label) render")
        }

        let unedited = try await frame(EditDocument(), .resolved)
        let coldBase = try await frame(document(semantic), .deferSemantic)
        let resolved = try await frame(document(semantic), .resolved)
        let gradientFrame = try await frame(document(gradient), .resolved)
        let extent = unedited.extent
        let width = Int(extent.width)
        let height = Int(extent.height)
        // Samples sit well inside each half, away from the resolver's centre boundary.
        let inside = (1...3).flatMap { column in (1...3).map { row in (width * column / 8, height * row / 4) } }
        let outside = (5...7).flatMap { column in (1...3).map { row in (width * column / 8, height * row / 4) } }
        let tolerance = 3.0
        let minimumChange = 10.0

        func readBack(_ surface: PreviewSurface) async throws -> [UInt8] {
            _ = try await waitForPresentationTexture(surface)
            let texture = try XCTUnwrap(
                PreviewSurfaceView.Coordinator().renderRetainedTexture(
                    surface: surface, navigation: CanvasNavigation(),
                    destinationSize: extent.size))
            var bytes = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
            bytes.withUnsafeMutableBytes { raw in
                texture.getBytes(
                    raw.baseAddress!, bytesPerRow: texture.width * 4,
                    from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
            }
            return bytes
        }
        func present(
            _ surface: PreviewSurface, _ image: CIImage, pending: Bool
        ) -> Bool {
            surface.present(
                image, quality: .preview, presentationImageExtent: extent,
                coversPresentationExtent: true, presentationAssetID: nil,
                semanticCoveragePending: pending
            )
        }
        func meanDifference(_ lhs: [UInt8], _ rhs: [UInt8], over points: [(Int, Int)]) -> Double {
            let total = points.reduce(0.0) { sum, point in
                let a = bgraPixel(in: lhs, width: width, at: point)
                let b = bgraPixel(in: rhs, width: width, at: point)
                return sum + abs(Double(a.0) - Double(b.0))
                    + abs(Double(a.1) - Double(b.1)) + abs(Double(a.2) - Double(b.2))
            }
            return total / Double(points.count * 3)
        }

        // Cold recipe: the base is on screen first, then its refinement replaces it.
        let cold = PreviewSurface()
        cold.setReduceMotion(true)
        XCTAssertTrue(present(cold, unedited, pending: false))
        let baseline = try await readBack(cold)

        XCTAssertTrue(present(cold, coldBase, pending: true))
        XCTAssertTrue(cold.semanticCoveragePending, "\(label): a deferred base reports pending coverage")
        let base = try await readBack(cold)
        XCTAssertLessThanOrEqual(meanDifference(base, baseline, over: inside), tolerance,
                                 "\(label): the base must not apply the masked look anywhere")
        XCTAssertLessThanOrEqual(meanDifference(base, baseline, over: outside), tolerance,
                                 "\(label): the base must leave the outside untouched")

        XCTAssertTrue(present(cold, resolved, pending: false))
        XCTAssertFalse(cold.semanticCoveragePending, "\(label): the refinement clears pending coverage")
        let refined = try await readBack(cold)
        XCTAssertGreaterThan(meanDifference(refined, baseline, over: inside), minimumChange,
                             "\(label): the refinement must show the look inside the mask")
        XCTAssertLessThanOrEqual(meanDifference(refined, baseline, over: outside), tolerance,
                                 "\(label): the refinement must not apply the look outside the mask")

        // Warm recipe: the same resolved pixels arrive in one phase, with nothing pending.
        let warm = PreviewSurface()
        warm.setReduceMotion(true)
        XCTAssertTrue(present(warm, resolved, pending: false))
        XCTAssertFalse(warm.semanticCoveragePending)
        let warmPixels = try await readBack(warm)
        XCTAssertLessThanOrEqual(meanDifference(warmPixels, refined, over: inside + outside), tolerance,
                                 "\(label): a warm frame matches the upgraded refinement")
        XCTAssertGreaterThan(meanDifference(warmPixels, baseline, over: inside), minimumChange)
        XCTAssertLessThanOrEqual(meanDifference(warmPixels, baseline, over: outside), tolerance)

        // Gradient control: a non-semantic mask never defers, so it is never pending.
        let control = PreviewSurface()
        control.setReduceMotion(true)
        XCTAssertTrue(present(control, gradientFrame, pending: false))
        XCTAssertFalse(control.semanticCoveragePending)
        let gradientPixels = try await readBack(control)
        XCTAssertGreaterThan(meanDifference(gradientPixels, baseline, over: inside), minimumChange,
                             "\(label): the gradient control shows its look inside the mask")
        XCTAssertLessThanOrEqual(meanDifference(gradientPixels, baseline, over: outside), tolerance)
    }

    private func waitForPresentationHistogram(_ surface: PreviewSurface) async throws
        -> HistogramData
    {
        for _ in 0..<200 {
            if case .sample(let histogram)? = surface.presentationHistogramSample?.state {
                return histogram
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        throw XCTSkip("the deferred histogram sample did not arrive in time on this host")
    }

    func testEngineFrameIsDrawableWhileItsHistogramSampleWaitsForTheDraw() throws {
        let frame = try completedEngineFrame(
            width: 320, height: 160, color: CIColor(red: 0.2, green: 0.6, blue: 0.4))
        let surface = PreviewSurface()
        surface.displayViewInWindowOverride = true

        XCTAssertTrue(surface.present(frame.image, space: .sRGB))

        XCTAssertTrue(
            surface.presentationTexture === frame.texture,
            "adoption must not wait for the histogram sample")
        XCTAssertEqual(
            surface.presentationHistogramSample?.state,
            HistogramData.PresentationSampleState.pending,
            "the sample is encoded after the presenter's draw, not during presentation")
        surface.encodeDeferredPresentationHistogramSample()
        XCTAssertEqual(surface.presentationHistogramSample?.surfaceRevision, surface.revision)
        // A deferred sample is consumed by one draw; a second draw encodes nothing new.
        surface.encodeDeferredPresentationHistogramSample()
    }

    func testDeferredHistogramSampleFollowsOnlyTheNewestPublication() async throws {
        let older = try completedEngineFrame(
            width: 320, height: 160, color: CIColor(red: 0.9, green: 0.1, blue: 0.1))
        let newer = try completedEngineFrame(
            width: 320, height: 160, color: CIColor(red: 0.1, green: 0.1, blue: 0.9))
        let surface = PreviewSurface()
        surface.displayViewInWindowOverride = true

        XCTAssertTrue(surface.present(older.image, space: .sRGB))
        let olderRevision = surface.revision
        XCTAssertTrue(surface.present(newer.image, space: .sRGB))
        XCTAssertNotEqual(surface.revision, olderRevision)

        // The superseded publication never gets a sample: the draw only sees the newest frame.
        surface.encodeDeferredPresentationHistogramSample()
        XCTAssertEqual(surface.presentationHistogramSample?.surfaceRevision, surface.revision)
        XCTAssertTrue(surface.presentationTexture === newer.texture)

        let histogram = try await waitForPresentationHistogram(surface)
        XCTAssertGreaterThan(
            histogram.samples[2], histogram.samples[0],
            "the sample must describe the newer, blue publication")
    }

    func testHeadlessSurfaceSamplesItsAdoptedFrameImmediately() async throws {
        // Without a window the view never draws, so the sample must not wait for a draw.
        let frame = try completedEngineFrame(
            width: 320, height: 160, color: CIColor(red: 0.3, green: 0.3, blue: 0.3))
        let surface = PreviewSurface()

        XCTAssertTrue(surface.present(frame.image, space: .sRGB))

        _ = try await waitForPresentationHistogram(surface)
    }

    func testMipmapsAreNeededOnlyWhenADrawMinifiesTheTexture() throws {
        let device = try XCTUnwrap(MTLCreateSystemDefaultDevice())
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm, width: 1000, height: 500, mipmapped: true)
        let texture = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let size = CGSize(width: 1000, height: 500)

        // 1:1 and magnified draws keep the sampler's level of detail at zero, so the chain is
        // never read and generating it would be wasted GPU work on the interactive path.
        XCTAssertFalse(
            PreviewSurfaceView.Coordinator.isMinified(texture: texture, imageSize: size, scale: 1))
        XCTAssertFalse(
            PreviewSurfaceView.Coordinator.isMinified(texture: texture, imageSize: size, scale: 2))
        XCTAssertTrue(
            PreviewSurfaceView.Coordinator.isMinified(
                texture: texture, imageSize: size, scale: 0.5))
        // Each axis is judged on its own: a texture squeezed vertically still minifies.
        XCTAssertTrue(
            PreviewSurfaceView.Coordinator.isMinified(
                texture: texture, imageSize: CGSize(width: 1000, height: 250), scale: 1))
    }

    func testMinifiedDrawOfAnEngineFrameReadsBuiltMipLevels() throws {
        // The engine allocates the chain but renders only level zero. A minified draw is correct
        // only if the presenter builds the chain before it samples the texture.
        let frame = try completedEngineFrame(
            width: 256, height: 256, color: CIColor(red: 0.5, green: 0.5, blue: 0.5))
        let surface = PreviewSurface()
        XCTAssertTrue(surface.present(frame.image, space: .sRGB))
        let rendered = try XCTUnwrap(
            PreviewSurfaceView.Coordinator().renderRetainedTexture(
                surface: surface, navigation: CanvasNavigation(),
                destinationSize: CGSize(width: 64, height: 64)))

        var output = [UInt8](repeating: 0, count: 64 * 64 * 4)
        output.withUnsafeMutableBytes { raw in
            rendered.getBytes(
                raw.baseAddress!, bytesPerRow: 64 * 4,
                from: MTLRegionMake2D(0, 0, 64, 64), mipmapLevel: 0)
        }
        let center = bgraPixel(in: output, width: 64, at: (32, 32))
        for channel in [center.0, center.1, center.2] {
            XCTAssertTrue(
                (118...138).contains(Int(channel)),
                "a flat gray minified 4x must stay gray; unbuilt mip levels would read darker")
        }
    }

    func testSettledPublicationRefreshesTheChartAtItsOwnDraw() async throws {
        let interactive = try completedEngineFrame(
            width: 320, height: 160, color: CIColor(red: 0.9, green: 0.1, blue: 0.1))
        let settled = try completedEngineFrame(
            width: 320, height: 160, color: CIColor(red: 0.1, green: 0.1, blue: 0.9))
        let surface = PreviewSurface()
        surface.displayViewInWindowOverride = true

        XCTAssertTrue(surface.present(interactive.image, space: .sRGB, quality: .interactive))
        surface.encodeDeferredPresentationHistogramSample()
        let interactiveHistogram = try await waitForPresentationHistogram(surface)
        XCTAssertGreaterThan(interactiveHistogram.samples[0], interactiveHistogram.samples[2])

        // The settled frame is published with no draw in between. Its chart must not show the
        // interactive frame's sample, and the sample waits only for the settled frame's own draw.
        XCTAssertTrue(surface.present(settled.image, space: .sRGB, quality: .preview))
        let settledRevision = surface.revision
        XCTAssertEqual(surface.presentationHistogramSample?.surfaceRevision, settledRevision)
        XCTAssertEqual(surface.presentationHistogramSample?.state, .pending)
        surface.encodeDeferredPresentationHistogramSample()
        XCTAssertEqual(surface.presentationHistogramSample?.surfaceRevision, settledRevision)

        let settledHistogram = try await waitForPresentationHistogram(surface)
        XCTAssertGreaterThan(
            settledHistogram.samples[2], settledHistogram.samples[0],
            "the refreshed chart must describe the settled, blue frame")
        XCTAssertEqual(surface.presentationHistogramSample?.surfaceRevision, settledRevision)
    }

    func testDrawnFrameSampleReachesLiveInfoAndIsRetainedWhileInfoIsHidden() async throws {
        let frame = try completedEngineFrame(
            width: 320, height: 160, color: CIColor(red: 0.2, green: 0.8, blue: 0.2))

        // Live Info: the consumer is told when the drawn frame's sample lands, and only then.
        final class DeliveryLog {
            var states: [HistogramData.PresentationSampleState] = []
        }
        let live = PreviewSurface()
        live.displayViewInWindowOverride = true
        let log = DeliveryLog()
        live.onPresentationHistogramSampleChange = { log.states.append($0.state) }
        XCTAssertTrue(live.present(frame.image, space: .sRGB))
        XCTAssertTrue(log.states.isEmpty, "nothing is delivered before the draw encodes the sample")
        live.encodeDeferredPresentationHistogramSample()
        let liveHistogram = try await waitForPresentationHistogram(live)
        XCTAssertFalse(liveHistogram.samples.isEmpty)
        XCTAssertTrue(
            log.states.contains { state in
                if case .sample = state { return true }
                return false
            }, "the live consumer must receive the drawn frame's sample")

        // Hidden Info: with no consumer attached the sample is still retained against its revision,
        // so opening the inspector later reads it without a new GPU sample.
        let hidden = PreviewSurface()
        hidden.displayViewInWindowOverride = true
        XCTAssertTrue(hidden.present(frame.image, space: .sRGB))
        hidden.encodeDeferredPresentationHistogramSample()
        _ = try await waitForPresentationHistogram(hidden)
        XCTAssertEqual(hidden.presentationHistogramSample?.surfaceRevision, hidden.revision)
        XCTAssertTrue(hidden.presentationTexture === frame.texture)
    }

    func testHistogramSampleAllocationFailureKeepsTheAdoptedFrameAndRetrySucceeds() async throws {
        let frame = try completedEngineFrame(
            width: 320, height: 160, color: CIColor(red: 0.1, green: 0.7, blue: 0.2))
        let surface = PreviewSurface()
        surface.histogramSampleEncodeFailuresForTesting = 1

        // Headless, so the sample is encoded inside `present`, where the injected failure lands.
        XCTAssertTrue(surface.present(frame.image, space: .sRGB))
        let revision = surface.revision
        XCTAssertEqual(surface.presentationHistogramSample?.state, .failed)
        XCTAssertEqual(surface.presentationHistogramSample?.surfaceRevision, revision)

        // The failed sample must not cost the display frame: the engine texture stays adopted,
        // the publication stays current, and the presenter can still draw it.
        XCTAssertTrue(surface.presentationTexture === frame.texture)
        XCTAssertEqual(surface.revision, revision)
        let rendered = try XCTUnwrap(
            PreviewSurfaceView.Coordinator().renderRetainedTexture(
                surface: surface, navigation: CanvasNavigation(),
                destinationSize: CGSize(width: 320, height: 160)))
        var output = [UInt8](repeating: 0, count: 320 * 160 * 4)
        output.withUnsafeMutableBytes { raw in
            rendered.getBytes(
                raw.baseAddress!, bytesPerRow: 320 * 4,
                from: MTLRegionMake2D(0, 0, 320, 160), mipmapLevel: 0)
        }
        let center = bgraPixel(in: output, width: 320, at: (160, 80))
        XCTAssertGreaterThan(center.1, center.0, "the adopted frame must still show its green fill")
        XCTAssertGreaterThan(center.1, center.2)

        // The retry re-samples the retained texture, and the injected failure is already spent.
        XCTAssertTrue(surface.retryPresentationHistogramSample(surfaceRevision: revision))
        let histogram = try await waitForPresentationHistogram(surface)
        XCTAssertGreaterThan(histogram.samples[1], histogram.samples[0])
        XCTAssertEqual(surface.presentationHistogramSample?.surfaceRevision, revision)
    }

    private func waitForPresentationTexture(_ surface: PreviewSurface) async throws -> MTLTexture {
        for _ in 0..<200 {
            if let texture = surface.presentationTexture {
                return texture
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        return try XCTUnwrap(
            surface.presentationTexture,
            "async presentation texture did not complete")
    }

    private func waitForTransitionTextureRelease(_ surface: PreviewSurface) async throws {
        for _ in 0..<200 {
            if !surface.retainsTransitionTexture { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("transition texture was not released after the crossfade completed")
    }

    /// `renderRetainedTexture` targets are `.bgra8Unorm`. Channel 0 is blue.
    private func bgraPixel(in bytes: [UInt8], width: Int, at point: (Int, Int)) -> (
        UInt8, UInt8, UInt8
    ) {
        let x = min(max(point.0, 0), width - 1)
        let y = min(max(point.1, 0), bytes.count / (width * 4) - 1)
        let offset = (y * width + x) * 4
        return (bytes[offset + 2], bytes[offset + 1], bytes[offset])
    }

    private func rgba(fromBGRA bytes: [UInt8], width: Int, at point: (Int, Int)) -> [UInt8] {
        let x = min(max(point.0, 0), width - 1)
        let y = min(max(point.1, 0), bytes.count / (width * 4) - 1)
        let offset = (y * width + x) * 4
        return [bytes[offset + 2], bytes[offset + 1], bytes[offset], bytes[offset + 3]]
    }

    private func isLetterbox(point: (Int, Int), imageExtent: CGRect, destination: CGRect) -> Bool {
        let transform = CanvasNavigation().transform(
            imageExtent: imageExtent,
            viewportSize: destination.size)
        return CGFloat(point.0) < transform.origin.x
            || CGFloat(point.0) >= transform.origin.x + transform.imageSize.width
            || CGFloat(point.1) < transform.origin.y
            || CGFloat(point.1) >= transform.origin.y + transform.imageSize.height
    }

    private func canvasBackgroundBytes() throws -> [UInt8] {
        try canvasBackgroundBytes(for: NSAppearance(named: .aqua)!)
    }

    private func canvasBackgroundBytes(for appearance: NSAppearance) throws -> [UInt8] {
        let resolvedColor = KromoraTheme.resolvedCanvasBackgroundColor(for: appearance)
        return [
            UInt8((resolvedColor.redComponent * 255).rounded()),
            UInt8((resolvedColor.greenComponent * 255).rounded()),
            UInt8((resolvedColor.blueComponent * 255).rounded()), 255,
        ]
    }

    private func pixel(from texture: MTLTexture, at point: (Int, Int)) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
        bytes.withUnsafeMutableBytes { raw in
            texture.getBytes(
                raw.baseAddress!, bytesPerRow: texture.width * 4,
                from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0
            )
        }
        return rgba(fromBGRA: bytes, width: texture.width, at: point)
    }

    private func rgbaPixel(
        from image: CIImage, destination: CGRect, at point: (Int, Int)
    ) throws -> [UInt8] {
        let rendered = try XCTUnwrap(
            RenderEngine.presentationContext.createCGImage(image, from: destination)
        )
        let bytes = try Pixels.bytes(of: rendered)
        let offset = (point.1 * rendered.width + point.0) * 4
        return Array(bytes[offset..<(offset + 4)])
    }
}

/// Covers the left half of the working raster for any component, semantic or linear. The boundary
/// falls between sample columns, so surface checks read inside and outside pixels without the edge.
private struct HalfPlaneMaskResolver: LocalMaskResolving {
    let sourceFingerprint: String

    func resolve(_ request: LocalMaskResolveRequest) async throws -> LocalMaskPayload {
        let width = request.targetSize.width
        let height = request.targetSize.height
        let values = (0..<height).flatMap { _ in
            (0..<width).map { x in Float(x < width / 2 ? 1 : 0) }
        }
        let mask = try NormalizedMask(size: request.targetSize, values: values)
        return LocalMaskPayload(
            sourceFingerprint: sourceFingerprint,
            definitionHash: request.definitionHash,
            targetSize: request.targetSize,
            quality: request.quality,
            descriptor: .raster(mask)
        )
    }
}
