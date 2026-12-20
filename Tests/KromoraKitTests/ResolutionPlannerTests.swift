import CoreGraphics
import XCTest
@testable import KromoraKit

@MainActor
final class ResolutionPlannerTests: TempDirectoryTestCase {
    private let native = CGSize(width: 6_000, height: 4_000)

    func testQuarterCropRequestsNativeDetailWhenItWouldOtherwiseUpscale() {
        var planner = ResolutionPlanner()
        let plan = planner.plan(
            nativeExtent: native,
            crop: CropAdjustments(normalizedRect: CGRect(x: 0.25, y: 0.25, width: 0.25, height: 0.25)),
            viewportSize: CGSize(width: 1_600, height: 1_200)
        )

        XCTAssertEqual(plan.sourceSize, native)
        XCTAssertTrue(plan.isNativeResolution)
        XCTAssertEqual(plan.cropRect, CGRect(x: 0.25, y: 0.25, width: 0.25, height: 0.25))
    }

    func testCommittedStraightenPresentationExtentUsesGeometryAABB() {
        let crop = CropAdjustments(
            normalizedRect: CGRect(x: 0.1, y: 0.2, width: 0.8, height: 0.4),
            straightenAngle: 35
        )
        var planner = ResolutionPlanner()
        let plan = planner.plan(
            nativeExtent: native, crop: crop, viewportSize: CGSize(width: 1_600, height: 1_200)
        )

        let geometry = RenderPipeline.geometryExtent(of: plan.sourceSize, for: crop)
        let expected = CGSize(
            width: crop.normalizedRect!.width * geometry.width,
            height: crop.normalizedRect!.height * geometry.height
        )

        XCTAssertEqual(plan.presentationImageExtent.size.width, expected.width, accuracy: 0.001)
        XCTAssertEqual(plan.presentationImageExtent.size.height, expected.height, accuracy: 0.001)
        XCTAssertEqual(
            plan.presentationImageExtent.width / plan.presentationImageExtent.height,
            expected.width / expected.height,
            accuracy: 0.000001
        )
        XCTAssertNil(
            plan.previewSourceROI(nativeExtent: native),
            "straightened presentation must not publish a pre-transform native ROI"
        )
        XCTAssertTrue(plan.coversPresentedPhoto(nativeExtent: native))
    }

    func testCommittedGeometryDeepZoomUsesAConservativeNativeROI() {
        var navigation = CanvasNavigation()
        navigation.setZoom(8)
        let crops = [
            CropAdjustments(straightenAngle: 35),
            CropAdjustments(flipHorizontal: true),
            CropAdjustments(verticalPerspective: 0.35, horizontalPerspective: -0.25),
        ]

        for crop in crops {
            var planner = ResolutionPlanner()
            let plan = planner.plan(
                nativeExtent: native, crop: crop,
                viewportSize: CGSize(width: 800, height: 600), navigation: navigation
            )
            let roi = try! XCTUnwrap(
                plan.previewSourceROI(nativeExtent: native),
                "deep geometry zoom should retain a viewport ROI"
            )

            XCTAssertFalse(plan.coversPresentedPhoto(nativeExtent: native))
            XCTAssertGreaterThanOrEqual(roi.minX, 0)
            XCTAssertGreaterThanOrEqual(roi.minY, 0)
            XCTAssertLessThanOrEqual(roi.maxX, native.width)
            XCTAssertLessThanOrEqual(roi.maxY, native.height)
            XCTAssertLessThan(
                roi.width * roi.height, native.width * native.height,
                "the geometry ROI should be smaller than the complete native frame"
            )
        }
    }

    func testFitDetailIsDiscreteAndHysteresisBoundsResizeTransitions() {
        var planner = ResolutionPlanner()
        let initial = planner.plan(nativeExtent: native, viewportSize: CGSize(width: 1_620, height: 1_080))
        XCTAssertEqual(initial.scale, 0.5, "the first adequate level should be reusable")
        XCTAssertEqual(initial.sourceSize, CGSize(width: 3_000, height: 2_000))

        let nearBoundary = planner.plan(nativeExtent: native, viewportSize: CGSize(width: 1_500, height: 1_000))
        XCTAssertEqual(nearBoundary.level, initial.level,
                       "small resize changes must not thrash the selected level")

        let lower = planner.plan(nativeExtent: native, viewportSize: CGSize(width: 1_200, height: 800))
        XCTAssertEqual(lower.scale, 0.25)

        let upgrade = planner.plan(nativeExtent: native, viewportSize: CGSize(width: 1_560, height: 1_040))
        XCTAssertEqual(upgrade.scale, 0.5)
    }

    func testPanelBackingPixelsAndZoomDriveThePlanWithoutExceedingNativeBounds() {
        var planner = ResolutionPlanner()
        let sideBySide = planner.plan(
            nativeExtent: native, viewportSize: CGSize(width: 800, height: 1_200)
        )
        XCTAssertEqual(sideBySide.sourceSize, CGSize(width: 1_500, height: 1_000))

        var navigation = CanvasNavigation()
        navigation.setZoom(8)
        let deep = planner.plan(
            nativeExtent: native, viewportSize: CGSize(width: 800, height: 1_200), navigation: navigation
        )
        XCTAssertEqual(deep.sourceSize, native)
        XCTAssertLessThanOrEqual(deep.sourceSize.width, native.width)
        XCTAssertLessThanOrEqual(deep.sourceSize.height, native.height)
        XCTAssertGreaterThan(deep.visibleSourceRect.width, 0)
        XCTAssertLessThan(deep.visibleSourceRect.width, native.width)
    }

    func testVerticalPanRequestsTheMatchingCoreImageSourceStrip() {
        let viewport = CGSize(width: 800, height: 600)
        let imageExtent = CGRect(origin: .zero, size: native)

        var topNavigation = CanvasNavigation()
        topNavigation.setZoom(8)
        topNavigation.pan(
            by: CGSize(width: 0, height: 10_000),
            imageExtent: imageExtent, viewportSize: viewport
        )
        var topPlanner = ResolutionPlanner()
        let top = topPlanner.plan(
            nativeExtent: native, viewportSize: viewport, navigation: topNavigation
        )

        var bottomNavigation = CanvasNavigation()
        bottomNavigation.setZoom(8)
        bottomNavigation.pan(
            by: CGSize(width: 0, height: -10_000),
            imageExtent: imageExtent, viewportSize: viewport
        )
        var bottomPlanner = ResolutionPlanner()
        let bottom = bottomPlanner.plan(
            nativeExtent: native, viewportSize: viewport, navigation: bottomNavigation
        )

        XCTAssertGreaterThan(
            top.visibleSourceRect.minY, bottom.visibleSourceRect.minY,
            "dragging the photo down must request the top of the source, not the bottom"
        )
        XCTAssertGreaterThan(top.visibleSourceRect.minY, native.height / 2)
        XCTAssertLessThan(bottom.visibleSourceRect.maxY, native.height / 2)
    }

    func testZoomInThenFitReturnsToFreshCompletePhotoPlanAndCacheIdentity() {
        let source = ImageSource(data: Data("zoom-round-trip".utf8), nativeExtent: native)
        let document = EditDocument()
        let viewport = CGSize(width: 1_600, height: 1_200)
        var navigation = CanvasNavigation()
        var planner = ResolutionPlanner()

        navigation.setZoom(8)
        let zoomed = planner.plan(
            nativeExtent: native, viewportSize: viewport, navigation: navigation
        )
        let zoomedRequest = RenderRequest(
            source: source, document: document, targetSize: zoomed.sourceSize,
            sourceROI: zoomed.previewSourceROI(nativeExtent: native), quality: .preview
        )
        XCTAssertNotNil(zoomedRequest.sourceROI)

        navigation.fit()
        let zoomedOut = planner.plan(
            nativeExtent: native, viewportSize: viewport, navigation: navigation
        )
        var freshPlanner = ResolutionPlanner()
        let fresh = freshPlanner.plan(
            nativeExtent: native, viewportSize: viewport, navigation: navigation
        )
        let zoomedOutRequest = RenderRequest(
            source: source, document: document, targetSize: zoomedOut.sourceSize,
            sourceROI: zoomedOut.previewSourceROI(nativeExtent: native), quality: .preview
        )
        let freshRequest = RenderRequest(
            source: source, document: document, targetSize: fresh.sourceSize,
            sourceROI: fresh.previewSourceROI(nativeExtent: native), quality: .preview
        )

        XCTAssertNil(zoomedOutRequest.sourceROI, "fit must request a complete source frame")
        XCTAssertEqual(zoomedOut, fresh, "fit after deep zoom must match a fresh planner")
        XCTAssertEqual(
            Self.previewCacheKey(for: zoomedOutRequest),
            Self.previewCacheKey(for: freshRequest),
            "the recovered fit request must address the same cache entry as a fresh render"
        )
    }

    func testAppViewModelDoesNotShareHysteresisBetweenRenderingSurfaces() {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        let quarterCrop = EditDocument(crop: CropAdjustments(
            normalizedRect: CGRect(x: 0.25, y: 0.25, width: 0.25, height: 0.25)
        ))
        let uncropped = EditDocument()
        let viewport = CGSize(width: 1_600, height: 1_200)

        let mainHighDetail = viewModel.resolutionPlan(
            for: quarterCrop, nativeExtent: native, viewportSize: viewport, surface: .mainPreview
        )
        XCTAssertTrue(mainHighDetail.isNativeResolution)

        // A shared planner would still be at native detail here and would only step down to .75
        // because of downgrade hysteresis. A comparison surface starts from its own adequate .5
        // level, so the high-detail main-preview request cannot pollute this request.
        let comparison = viewModel.resolutionPlan(
            for: uncropped, nativeExtent: native, viewportSize: viewport,
            surface: .comparisonBaseline
        )
        XCTAssertEqual(comparison.scale, 0.5)

        let histogram = viewModel.resolutionPlan(
            for: uncropped, nativeExtent: native, viewportSize: viewport, surface: .histogram
        )
        XCTAssertEqual(histogram.scale, 0.5)
    }

    func testThumbnailScalePlansDetailForTheCroppedOutput() {
        let source = ImageSource(data: Data(), nativeExtent: native)
        let request = RenderRequest(
            source: source,
            document: EditDocument(crop: CropAdjustments(normalizedRect: CGRect(
                x: 0.25, y: 0.25, width: 0.25, height: 0.25
            ))),
            targetSize: CGSize(width: 240, height: 240),
            quality: .thumbnail,
            output: .raster
        )

        XCTAssertEqual(
            request.renderScale,
            .preview(maxSize: CGSize(width: 960, height: 960)),
            "thumbnail source planning must reserve pixels for the committed crop"
        )
    }

    private static func previewCacheKey(for request: RenderRequest) -> PreviewCacheKey {
        PreviewCacheKey(
            source: RenderSourceFingerprint(request.source),
            documentHash: RenderCacheHash.digest(request.document),
            lutFingerprint: request.lut?.cacheFingerprint ?? "none",
            targetScale: RenderScaleKey(
                request.renderScale, nativeExtent: request.source.nativeExtent),
            sourceROI: request.sourceROI,
            presentationROI: request.presentationROI,
            quality: request.quality,
            space: request.space,
            pipelineVersion: RenderPipeline.pixelEpoch
        )
    }

    func testThumbnailScalePreservesChangingCropAspectRatio() {
        let source = ImageSource(data: Data(), nativeExtent: native)
        let request = RenderRequest(
            source: source,
            document: EditDocument(crop: CropAdjustments(normalizedRect: CGRect(
                x: 0.1, y: 0.1, width: 0.8, height: 0.3
            ))),
            targetSize: CGSize(width: 240, height: 240),
            quality: .thumbnail,
            output: .raster
        )

        guard case .preview(let size) = request.renderScale else {
            return XCTFail("thumbnail requests must use preview scaling")
        }
        XCTAssertEqual(size.width, 300, accuracy: 0.000_001)
        XCTAssertEqual(
            size.height, 800, accuracy: 0.000_001,
            "the source box must account for both crop dimensions, not only its area"
        )
    }

    /// KRMA-1286: a zoomed partial render is requested over whole pixels of the decode grid. A
    /// fractional origin is resampled by the render path and shifts the detail, so the request must
    /// land on the grid the texture is encoded on.
    func testRenderROISnapsOutwardToWholePixelsOfTheDecodeGrid() {
        var navigation = CanvasNavigation()
        let viewport = CGSize(width: 301, height: 201)
        navigation.updateGeometry(imageExtent: CGRect(origin: .zero, size: native), viewportSize: viewport)
        navigation.setZoom(8)
        var planner = ResolutionPlanner()
        let plan = planner.plan(
            nativeExtent: native, viewportSize: viewport, navigation: navigation
        )
        XCTAssertFalse(plan.coversPresentedPhoto(nativeExtent: native))

        let grid = plan.renderPresentationROI
        let pixels = CGRect(
            x: grid.minX * plan.presentationGeometrySize.width,
            y: grid.minY * plan.presentationGeometrySize.height,
            width: grid.width * plan.presentationGeometrySize.width,
            height: grid.height * plan.presentationGeometrySize.height
        )
        for edge in [pixels.minX, pixels.minY, pixels.maxX, pixels.maxY] {
            XCTAssertEqual(edge, edge.rounded(), accuracy: 0.000_01,
                           "the render ROI must start and end on whole pixels")
        }
        XCTAssertTrue(
            pixels.insetBy(dx: -0.000_1, dy: -0.000_1).contains(
                CGRect(
                    x: plan.visiblePresentationRect.minX * plan.presentationGeometrySize.width,
                    y: plan.visiblePresentationRect.minY * plan.presentationGeometrySize.height,
                    width: plan.visiblePresentationRect.width * plan.presentationGeometrySize.width,
                    height: plan.visiblePresentationRect.height * plan.presentationGeometrySize.height)),
            "the snapped ROI must still contain every visible pixel")
        XCTAssertEqual(plan.renderSourceROI.width, grid.width * native.width, accuracy: 0.000_1,
                       "at native detail the source ROI and the presentation ROI share one grid")
    }

    func testRenderROIIsTheWholeCropWhenTheViewportCoversIt() {
        var planner = ResolutionPlanner()
        let plan = planner.plan(
            nativeExtent: native, viewportSize: CGSize(width: 1_600, height: 1_200)
        )
        XCTAssertEqual(plan.renderPresentationROI, CGRect(x: 0, y: 0, width: 1, height: 1))
        XCTAssertNil(plan.previewSourceROI(nativeExtent: native))
    }
}
