import CoreImage
import Metal
import MetalKit
import XCTest

@testable import KromoraKit

/// KRMA-1318 (P3-03): the shared presenter that both the AppKit and UIKit hosts drive. These tests
/// import no AppKit or UIKit symbol outside `#if os(...)` branches, so the portable iOS plans
/// compile and run them on a simulator and `swift test` runs the same code on the Mac. Pixels are
/// read back from the drawable the presenter submitted, not from an offscreen stand-in, because the
/// layer colour tag, the canvas colour and the planned-extent mapping only exist on that path.
@MainActor
final class PreviewPresenterPortableTests: XCTestCase {
    private final class TrackingMTKView: MTKView {
        private(set) var redrawRequestCount = 0

        override func setNeedsDisplay(_ rect: CGRect) {
            redrawRequestCount += 1
            super.setNeedsDisplay(rect)
        }
    }

    /// Records every drawable the presenter asked for, so a test can read back what was drawn.
    private final class DrawableLog {
        private(set) var drawables: [any CAMetalDrawable] = []
        func record(_ drawable: (any CAMetalDrawable)?) -> (any CAMetalDrawable)? {
            if let drawable { drawables.append(drawable) }
            return drawable
        }
    }

    private struct Harness {
        let surface: PreviewSurface
        let coordinator: PreviewSurfaceView.Coordinator
        let view: MTKView
        let log: DrawableLog
    }

    private static let side: CGFloat = 200

    /// A device-backed paused view that is never placed in a window, with a fixed drawable so the
    /// pixel size does not depend on the screen scale of the host running the test.
    private func makeHarness(
        viewType: MTKView.Type = TrackingMTKView.self, size: CGFloat = side
    ) -> Harness {
        let surface = PreviewSurface()
        surface.attachPresentationLifecycle()
        surface.zeroPresentedTimeFallback = { 1 }
        let coordinator = PreviewSurfaceView.Coordinator()
        let view = viewType.init(
            frame: CGRect(x: 0, y: 0, width: size, height: size),
            device: RenderEngine.presentationDevice)
        view.enableSetNeedsDisplay = true
        view.isPaused = true
        view.framebufferOnly = false
        view.autoResizeDrawable = false
        view.drawableSize = CGSize(width: size, height: size)
        view.colorPixelFormat = PreviewSurface.presentationPixelFormat
        view.delegate = coordinator
        surface.attachDisplayView(view)
        coordinator.attach(surface)
        coordinator.view = view
        let log = DrawableLog()
        coordinator.drawableSource = { log.record($0.currentDrawable) }
        return Harness(surface: surface, coordinator: coordinator, view: view, log: log)
    }

    private let source = ImageSource(
        url: URL(fileURLWithPath: "/tmp/presenter-portable-test.png"),
        nativeExtent: CGSize(width: 16, height: 16))

    /// Publishes with the telemetry record a production frame carries, which is what gives the
    /// presentation a revision to submit, confirm, skip or roll back.
    @discardableResult
    private func publish(
        _ harness: Harness, _ image: CIImage, revision: UInt64, onPresented: (() -> Void)? = nil
    ) -> Bool {
        let telemetry = LiveEditTelemetry()
        let request = RenderRequest(
            source: source, document: EditDocument(), quality: .interactive, output: .raster)
        telemetry.input(source: source, request: request, revision: revision, time: 10)
        return harness.surface.present(
            image, revision: revision, telemetry: telemetry, source: source,
            materializesPresentationTexture: false, onPresented: onPresented)
    }

    private func solid(_ color: CIColor, _ width: CGFloat, _ height: CGFloat) -> CIImage {
        CIImage(color: color).cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }

    /// Top half red, bottom half blue in Core Image's y-up space.
    private func redOverBlue(width: CGFloat, height: CGFloat) -> CIImage {
        let top = solid(CIColor(red: 1, green: 0, blue: 0), width, height / 2)
            .transformed(by: CGAffineTransform(translationX: 0, y: height / 2))
        return top.composited(over: solid(CIColor(red: 0, green: 0, blue: 1), width, height))
    }

    private func waitForTexture(_ surface: PreviewSurface) async throws {
        for _ in 0..<500 where surface.presentationTexture == nil {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertNotNil(surface.presentationTexture, "the completed texture did not materialize")
    }

    /// Completes once the draw in flight has been submitted, executed and reported back.
    private func settle(_ coordinator: PreviewSurfaceView.Coordinator) async throws {
        // Command buffers on one queue execute in commit order, so an empty buffer that has
        // completed proves every draw committed before it has too.
        let marker = try XCTUnwrap(RenderEngine.presentationQueue.makeCommandBuffer())
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            marker.addCompletedHandler { _ in continuation.resume() }
            marker.commit()
        }
        for _ in 0..<500 where coordinator.isDrawing {
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTAssertFalse(coordinator.isDrawing, "the submitted draw never reported completion")
    }

    private struct Pixels {
        let width: Int
        let height: Int
        let rgba: [Float]

        func at(_ x: Int, _ y: Int) -> (r: Float, g: Float, b: Float) {
            let offset = (min(max(y, 0), height - 1) * width + min(max(x, 0), width - 1)) * 4
            return (rgba[offset], rgba[offset + 1], rgba[offset + 2])
        }
    }

    private func read(_ drawable: any CAMetalDrawable) throws -> Pixels {
        let texture = drawable.texture
        XCTAssertEqual(texture.pixelFormat, .rgba16Float)
        var halves = [Float16](repeating: 0, count: texture.width * texture.height * 4)
        halves.withUnsafeMutableBytes { raw in
            texture.getBytes(
                raw.baseAddress!, bytesPerRow: texture.width * 8,
                from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        }
        return Pixels(width: texture.width, height: texture.height, rgba: halves.map(Float.init))
    }

    private func draw(_ harness: Harness) async throws -> Pixels {
        let count = harness.log.drawables.count
        // `MTKView.draw()` releases its cached drawable after the delegate returns, so each call
        // draws into a fresh one. Calling the delegate directly would reuse the first drawable.
        harness.view.draw()
        XCTAssertEqual(harness.log.drawables.count, count + 1, "the draw must submit a drawable")
        try await settle(harness.coordinator)
        return try read(try XCTUnwrap(harness.log.drawables.last))
    }

    private func canvas(_ harness: Harness) -> MTLClearColor {
        PreviewSurfaceView.Coordinator.canvasBackgroundClearColor(
            for: harness.view.canvasAppearance)
    }

    private func assertCanvas(
        _ pixel: (r: Float, g: Float, b: Float), _ clear: MTLClearColor, _ message: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(Double(pixel.r), clear.red, accuracy: 0.01, message, file: file, line: line)
        XCTAssertEqual(
            Double(pixel.g), clear.green, accuracy: 0.01, message, file: file, line: line)
        XCTAssertEqual(Double(pixel.b), clear.blue, accuracy: 0.01, message, file: file, line: line)
    }

    /// `CIColor` red/blue are sRGB; the presenter writes the working space (Display P3 here), so a
    /// pure primary lands near, not on, the unit corner. The tests only need the hue.
    private func assertRed(
        _ pixel: (r: Float, g: Float, b: Float), _ message: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertGreaterThan(pixel.r, 0.8, message, file: file, line: line)
        XCTAssertLessThan(pixel.g, 0.3, message, file: file, line: line)
        XCTAssertLessThan(pixel.b, 0.3, message, file: file, line: line)
    }

    private func assertBlue(
        _ pixel: (r: Float, g: Float, b: Float), _ message: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertLessThan(pixel.r, 0.3, message, file: file, line: line)
        XCTAssertLessThan(pixel.g, 0.3, message, file: file, line: line)
        XCTAssertGreaterThan(pixel.b, 0.8, message, file: file, line: line)
    }

    // MARK: Colour tag

    func testLayerColourSpaceFollowsTheFrameWorkingSpace() throws {
        let harness = makeHarness()
        harness.coordinator.drawableSource = { _ in nil }
        for space in [WorkingSpace.displayP3, .sRGB, .displayP3] {
            XCTAssertTrue(
                harness.surface.present(
                    solid(CIColor(red: 1, green: 0, blue: 0), 16, 16), space: space,
                    materializesPresentationTexture: false))
            harness.coordinator.draw(in: harness.view)
            XCTAssertEqual(
                harness.view.presentationColorSpace?.name, space.cgColorSpace.name,
                "the layer must be tagged with the space the drawable was written in")
        }
    }

    // MARK: Geometry

    /// A raster smaller than its planned extent (an embedded first frame, a below-target
    /// interactive frame) is mapped onto that extent; it must cover the canvas, not a corner.
    func testRasterSmallerThanItsPlannedExtentCoversTheCanvasOnBothDrawPaths() async throws {
        for materializes in [true, false] {
            let harness = makeHarness()
            let planned = CGRect(x: 0, y: 0, width: 400, height: 400)
            XCTAssertTrue(
                harness.surface.present(
                    solid(CIColor(red: 1, green: 0, blue: 0), 50, 50),
                    presentationImageExtent: planned, coversPresentationExtent: true,
                    materializesPresentationTexture: materializes))
            if materializes { try await waitForTexture(harness.surface) }
            let pixels = try await draw(harness)
            let path = materializes ? "Metal texture" : "Core Image fallback"
            for point in [(5, 5), (194, 5), (5, 194), (194, 194), (100, 100)] {
                assertRed(pixels.at(point.0, point.1), "\(path): \(point) must be the photo")
            }
        }
    }

    func testLetterboxIsTheCanvasColourAndThePhotoIsUpright() async throws {
        let harness = makeHarness()
        let extent = CGRect(x: 0, y: 0, width: 100, height: 50)
        XCTAssertTrue(
            harness.surface.present(
                redOverBlue(width: 100, height: 50),
                presentationImageExtent: extent, coversPresentationExtent: true))
        try await waitForTexture(harness.surface)
        let pixels = try await draw(harness)

        // 2:1 photo fitted into the square drawable: rows 50..<150 are the photo.
        assertCanvas(
            pixels.at(100, 10), canvas(harness), "above the photo is canvas, not clear black")
        assertCanvas(pixels.at(100, 190), canvas(harness), "below the photo is canvas")
        assertRed(pixels.at(100, 70), "the top of the photo is the top of the image")
        assertBlue(pixels.at(100, 130), "the bottom of the photo is the bottom of the image")
    }

    // MARK: Redraw on any visible change

    func testViewportOnlyAndRotationOnlyChangesRedraw() async throws {
        let harness = makeHarness(viewType: PreviewMTKView.self)
        let preview = try XCTUnwrap(harness.view as? PreviewMTKView)
        let extent = CGRect(x: 0, y: 0, width: 100, height: 50)
        XCTAssertTrue(
            harness.surface.present(
                redOverBlue(width: 100, height: 50),
                presentationImageExtent: extent, coversPresentationExtent: true))
        try await waitForTexture(harness.surface)
        let full = try await draw(harness)
        assertRed(full.at(100, 70), "baseline: photo centred in the full viewport")

        // Same revision, navigation and drawable size: only the visible area shrinks.
        preview.viewportSize = CGSize(width: 100, height: 100)
        let viewport = try await draw(harness)
        assertCanvas(viewport.at(150, 30), canvas(harness), "outside the narrowed viewport")
        assertRed(viewport.at(50, 35), "the photo now fits the narrowed viewport")

        // Same again, but the view-space rotation turns the photo a quarter turn.
        harness.coordinator.viewSpaceRotationAngle = 90
        let rotated = try await draw(harness)
        // The 2:1 photo is now 1:2 inside the 100x100 viewport: columns 25..<75.
        let left = rotated.at(35, 50)
        let right = rotated.at(65, 50)
        XCTAssertGreaterThan(
            abs(left.r - right.r) + abs(left.b - right.b), 1,
            "a quarter turn moves the red/blue split from top/bottom to left/right")
    }

    func testDrawableResizeRedrawsAtTheNewSize() async throws {
        let harness = makeHarness()
        let extent = CGRect(x: 0, y: 0, width: 64, height: 64)
        XCTAssertTrue(
            harness.surface.present(
                solid(CIColor(red: 1, green: 0, blue: 0), 64, 64),
                presentationImageExtent: extent, coversPresentationExtent: true))
        try await waitForTexture(harness.surface)
        var reported: [CGSize] = []
        harness.coordinator.onDrawableSizeChange = { reported.append($0) }
        let first = try await draw(harness)
        XCTAssertEqual(first.width, 200)

        harness.view.drawableSize = CGSize(width: 100, height: 100)
        harness.coordinator.mtkView(harness.view, drawableSizeWillChange: harness.view.drawableSize)
        let second = try await draw(harness)
        XCTAssertEqual(second.width, 100)
        assertRed(second.at(50, 50), "the frame is redrawn into the smaller drawable")
        XCTAssertEqual(reported.last, CGSize(width: 100, height: 100))
    }

    // MARK: Source identity

    /// Surface revisions are not unique across surfaces. Two surfaces at the same revision must
    /// still repaint when the view switches, or the previous photo stays on screen.
    func testSwitchingSurfacesRedrawsEvenAtTheSameRevision() async throws {
        let harness = makeHarness()
        let other = PreviewSurface()
        other.attachPresentationLifecycle()
        other.zeroPresentedTimeFallback = { 1 }
        let extent = CGRect(x: 0, y: 0, width: 64, height: 64)
        XCTAssertTrue(
            harness.surface.present(
                solid(CIColor(red: 1, green: 0, blue: 0), 64, 64),
                presentationImageExtent: extent, coversPresentationExtent: true))
        XCTAssertTrue(
            other.present(
                solid(CIColor(red: 0, green: 0, blue: 1), 64, 64),
                presentationImageExtent: extent, coversPresentationExtent: true))
        XCTAssertEqual(harness.surface.revision, other.revision)
        try await waitForTexture(harness.surface)
        try await waitForTexture(other)
        assertRed(try await draw(harness).at(100, 100), "the first surface is shown")

        harness.surface.detachDisplayView(harness.view)
        other.attachDisplayView(harness.view)
        harness.coordinator.attach(other)
        assertBlue(try await draw(harness).at(100, 100), "the second surface replaces it")
    }

    func testCompletionFromAReplacedSurfaceIsFencedFromTheCurrentOne() async throws {
        let harness = makeHarness()
        let other = PreviewSurface()
        other.attachPresentationLifecycle()
        var oldConfirmed = false
        XCTAssertTrue(
            publish(
                harness, solid(CIColor(red: 1, green: 0, blue: 0), 16, 16), revision: 1,
                onPresented: { oldConfirmed = true }))
        let oldRevision = try XCTUnwrap(harness.surface.pendingPresentationRevision())
        let oldGeneration = harness.coordinator.attachmentGeneration
        harness.coordinator.attach(other)
        XCTAssertNotEqual(harness.coordinator.attachmentGeneration, oldGeneration)
        let tracking = try XCTUnwrap(harness.view as? TrackingMTKView)
        let baseline = tracking.redrawRequestCount

        harness.coordinator.drawableReportedPresentation(
            revision: oldRevision, time: 1, on: harness.surface, generation: oldGeneration)

        XCTAssertTrue(
            oldConfirmed, "the surface that submitted the frame still hears its own result")
        XCTAssertEqual(harness.coordinator.fencedPresentationCallbacks, 1)
        XCTAssertEqual(
            tracking.redrawRequestCount, baseline,
            "a callback from the replaced attachment must not disturb the current surface")

        let late = PreviewSurfaceView.Coordinator.SubmittedDraw(
            drawRevision: harness.surface.revision, navigation: CanvasNavigation(),
            viewSpaceRotationAngle: 0, drawableSize: (200, 200),
            viewportSize: CGSize(width: 200, height: 200), textureGeneration: 0,
            presentationRevision: nil, displayRevision: nil, attachmentGeneration: oldGeneration)
        harness.coordinator.finishSubmittedDraw(
            late, on: harness.surface, succeeded: true, gpuCompletion: 1)
        XCTAssertFalse(harness.coordinator.isDrawing)
    }

    // MARK: Failure and starvation

    /// The rollback takes the surface's display revision, not the producer revision the frame
    /// was published under; a mix-up leaves the rejected frame as the settled one.
    func testFailedBufferRollsBackTheDisplayRevisionAndReportsTheFailure() throws {
        let harness = makeHarness()
        var failures = 0
        harness.surface.onPresentationFailure = { failures += 1 }
        let previous = solid(CIColor(red: 1, green: 0, blue: 0), 16, 16)
        XCTAssertTrue(
            harness.surface.present(previous, revision: 41, materializesPresentationTexture: false))
        harness.surface.markPresentationSucceeded(
            displayRevision: try XCTUnwrap(harness.surface.pendingDisplayRevision()))
        XCTAssertTrue(
            harness.surface.present(
                solid(CIColor(red: 0, green: 0, blue: 1), 16, 16), revision: 7,
                materializesPresentationTexture: false))
        let display = try XCTUnwrap(harness.surface.pendingDisplayRevision())
        XCTAssertNotEqual(display, 7, "the display revision is not the producer revision")
        let draw = PreviewSurfaceView.Coordinator.SubmittedDraw(
            drawRevision: harness.surface.revision, navigation: CanvasNavigation(),
            viewSpaceRotationAngle: 0, drawableSize: (200, 200),
            viewportSize: CGSize(width: 200, height: 200), textureGeneration: 0,
            presentationRevision: 7, displayRevision: display,
            attachmentGeneration: harness.coordinator.attachmentGeneration)

        harness.coordinator.finishSubmittedDraw(
            draw, on: harness.surface, succeeded: false, gpuCompletion: 1)

        XCTAssertTrue(harness.surface.image === previous, "the last valid frame is restored")
        XCTAssertNil(harness.surface.pendingDisplayRevision())
        XCTAssertEqual(failures, 1)
    }

    func testUnavailableDrawableRetriesAndConfirmsOnlyAfterThePresentedCallback() async throws {
        let harness = makeHarness()
        var confirmed = false
        harness.coordinator.drawableSource = { _ in nil }
        XCTAssertTrue(
            publish(
                harness, solid(CIColor(red: 1, green: 0, blue: 0), 16, 16), revision: 1,
                onPresented: { confirmed = true }))
        let tracking = try XCTUnwrap(harness.view as? TrackingMTKView)
        let baseline = tracking.redrawRequestCount

        harness.coordinator.draw(in: harness.view)

        XCTAssertNotNil(
            harness.surface.pendingPresentationRevision(),
            "a draw with no drawable must leave the frame pending")
        for _ in 0..<200 where tracking.redrawRequestCount == baseline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(
            tracking.redrawRequestCount, baseline + 1, "the starved draw schedules a retry")

        harness.coordinator.drawableSource = { harness.log.record($0.currentDrawable) }
        harness.coordinator.draw(in: harness.view)
        XCTAssertNil(harness.surface.pendingPresentationRevision(), "the retry submits the frame")
        try await settle(harness.coordinator)
        // Confirmation is asynchronous. Devices and the Mac confirm from the drawable's presented
        // handler; the simulator SDK has none, so command-buffer completion stands in there.
        for _ in 0..<400 where !confirmed {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertTrue(confirmed, "the submitted frame confirms through the presentation callback")
    }

    // MARK: Foreground replay

    func testDisplayNotificationsRedrawUntilTheObservationStops() async throws {
        let harness = makeHarness()
        let tracking = try XCTUnwrap(harness.view as? TrackingMTKView)
        let name = try XCTUnwrap(PreviewSurfaceView.Coordinator.displayChangeNotifications.first)
        harness.coordinator.startDisplayObservation()
        let baseline = tracking.redrawRequestCount

        NotificationCenter.default.post(name: name, object: nil)
        for _ in 0..<200 where tracking.redrawRequestCount == baseline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(tracking.redrawRequestCount, baseline + 1)

        harness.coordinator.stopDisplayObservation()
        NotificationCenter.default.post(name: name, object: nil)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(
            tracking.redrawRequestCount, baseline + 1, "a dismantled view must not redraw")
    }

    #if os(iOS)
        // MARK: UIKit host

        func testDrawableTracksBoundsTimesNativeScale() throws {
            let view = PreviewMTKView(
                frame: CGRect(x: 0, y: 0, width: 80, height: 60),
                device: RenderEngine.presentationDevice)
            view.autoResizeDrawable = true
            view.contentScaleFactor = 3
            view.setNeedsLayout()
            view.layoutIfNeeded()
            XCTAssertEqual(view.drawableSize, CGSize(width: 240, height: 180))

            view.frame = CGRect(x: 0, y: 0, width: 40, height: 30)
            view.layoutIfNeeded()
            XCTAssertEqual(view.drawableSize, CGSize(width: 120, height: 90))
        }

        func testHitTestingHonoursIgnoresHitsAndTheStableViewport() {
            let view = PreviewMTKView(
                frame: CGRect(x: 0, y: 0, width: 100, height: 100),
                device: RenderEngine.presentationDevice)
            XCTAssertTrue(view.hitTest(CGPoint(x: 50, y: 50), with: nil) === view)
            view.viewportSize = CGSize(width: 100, height: 40)
            XCTAssertNil(
                view.hitTest(CGPoint(x: 50, y: 80), with: nil), "below the visible viewport")
            XCTAssertTrue(view.hitTest(CGPoint(x: 50, y: 20), with: nil) === view)
            view.ignoresHits = true
            XCTAssertNil(
                view.hitTest(CGPoint(x: 50, y: 20), with: nil), "an overlay owns the touch")
        }
    #endif
}
