import XCTest
import os
import CoreGraphics
import CoreImage
import Combine
@testable import KromoraKit

final class CanvasNavigationTests: XCTestCase {
    private let landscape = CGRect(x: 0, y: 0, width: 400, height: 200)
    private let viewport = CGSize(width: 300, height: 300)

    private func assertPoint(
        _ actual: CGPoint, equals expected: CGPoint, accuracy: CGFloat = 0.000_001,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(actual.x, expected.x, accuracy: accuracy, file: file, line: line)
        XCTAssertEqual(actual.y, expected.y, accuracy: accuracy, file: file, line: line)
    }

    func testFitShowsTheWholeImageAndCentersIt() {
        let navigation = CanvasNavigation()
        let transform = navigation.transform(imageExtent: landscape, viewportSize: viewport)

        XCTAssertEqual(transform.scale, 0.75, accuracy: 0.000_001)
        XCTAssertEqual(transform.imageSize, CGSize(width: 300, height: 150))
        XCTAssertEqual(transform.origin, CGPoint(x: 0, y: 75))
    }

    func testFillCoversTheViewport() {
        var navigation = CanvasNavigation()
        navigation.fill()
        let transform = navigation.transform(imageExtent: landscape, viewportSize: viewport)

        XCTAssertEqual(transform.scale, 1.5, accuracy: 0.000_001)
        XCTAssertGreaterThanOrEqual(transform.imageSize.width, viewport.width)
        XCTAssertGreaterThanOrEqual(transform.imageSize.height, viewport.height)
        XCTAssertEqual(transform.origin.y, 0, accuracy: 0.000_001)
    }

    func testFitCentersAPortraitImageInALandscapeViewport() {
        let navigation = CanvasNavigation()
        let portrait = CGRect(x: 0, y: 0, width: 200, height: 400)
        let viewport = CGSize(width: 400, height: 200)
        let transform = navigation.transform(imageExtent: portrait, viewportSize: viewport)

        XCTAssertEqual(transform.scale, 0.5, accuracy: 0.000_001)
        XCTAssertEqual(transform.imageSize, CGSize(width: 100, height: 200))
        XCTAssertEqual(transform.origin.x, 150, accuracy: 0.000_001)
        XCTAssertEqual(transform.origin.y, 0, accuracy: 0.000_001)
    }

    func testFillCoversALandscapeViewportWithAPortraitImage() {
        var navigation = CanvasNavigation()
        navigation.fill()
        let portrait = CGRect(x: 0, y: 0, width: 200, height: 400)
        let viewport = CGSize(width: 400, height: 200)
        let transform = navigation.transform(imageExtent: portrait, viewportSize: viewport)

        XCTAssertEqual(transform.scale, 2, accuracy: 0.000_001)
        XCTAssertEqual(transform.imageSize.width, viewport.width, accuracy: 0.000_001)
        XCTAssertGreaterThan(transform.imageSize.height, viewport.height)
        XCTAssertEqual(transform.origin.x, 0, accuracy: 0.000_001)
        XCTAssertLessThan(transform.origin.y, 0)
    }

    /// Fill's base scale is 2× Fit for this landscape image in a square viewport. A gesture factor
    /// is a change to what is on screen, so the first zoom step must start from the Fill scale.
    func testZoomInFromFillStartsFromTheDisplayedFillScale() {
        var navigation = CanvasNavigation()
        navigation.fill()
        let before = navigation.transform(imageExtent: landscape, viewportSize: viewport).scale
        XCTAssertEqual(before, 1.5, accuracy: 0.000_001)

        navigation.zoom(by: 1.01, at: CGPoint(x: 150, y: 150),
                        imageExtent: landscape, viewportSize: viewport)
        let after = navigation.transform(imageExtent: landscape, viewportSize: viewport).scale

        XCTAssertEqual(navigation.mode, .custom)
        XCTAssertEqual(after / before, 1.01, accuracy: 0.000_001,
                       "Fill must enlarge by the gesture factor, not snap back toward Fit")
    }

    func testZoomOutFromFillIsContinuousAndNeverJumpsToFit() {
        var navigation = CanvasNavigation()
        navigation.fill()
        let before = navigation.transform(imageExtent: landscape, viewportSize: viewport).scale

        navigation.zoom(by: 0.99, at: CGPoint(x: 150, y: 150),
                        imageExtent: landscape, viewportSize: viewport)
        let after = navigation.transform(imageExtent: landscape, viewportSize: viewport).scale

        XCTAssertEqual(after / before, 0.99, accuracy: 0.000_001)
    }

    func testZoomOutPastFitStopsAtFitAndStaysThere() {
        var navigation = CanvasNavigation()
        // The canvas reports its geometry before any gesture; that sets the Fit minimum.
        navigation.updateGeometry(imageExtent: landscape, viewportSize: viewport)
        navigation.fill()
        navigation.zoom(by: 0.1, at: CGPoint(x: 150, y: 150),
                        imageExtent: landscape, viewportSize: viewport)
        let fit = navigation.transform(imageExtent: landscape, viewportSize: viewport).scale
        XCTAssertEqual(fit, 0.75, accuracy: 0.000_001)

        let atLimit = navigation
        navigation.zoom(by: 0.5, at: CGPoint(x: 150, y: 150),
                        imageExtent: landscape, viewportSize: viewport)
        XCTAssertEqual(navigation, atLimit, "a gesture at the minimum must be stationary")
    }

    func testZoomInFromFillKeepsThePointerImagePointFixed() {
        var navigation = CanvasNavigation()
        navigation.fill()
        let pointer = CGPoint(x: 150, y: 150)
        let before = navigation.transform(imageExtent: landscape, viewportSize: viewport)
        let imagePoint = CGPoint(
            x: (pointer.x - before.origin.x) / before.scale,
            y: (pointer.y - before.origin.y) / before.scale)

        navigation.zoom(by: 1.2, at: pointer, imageExtent: landscape, viewportSize: viewport)
        let after = navigation.transform(imageExtent: landscape, viewportSize: viewport)

        XCTAssertEqual(after.origin.x + imagePoint.x * after.scale, pointer.x, accuracy: 0.000_001)
        XCTAssertEqual(after.origin.y + imagePoint.y * after.scale, pointer.y, accuracy: 0.000_001)
    }

    func testZoomAtTheMaximumIsStationary() {
        var navigation = CanvasNavigation()
        navigation.setZoom(CanvasNavigation.maximumZoom)
        let atLimit = navigation
        navigation.zoom(by: 2, at: CGPoint(x: 10, y: 10), imageExtent: landscape, viewportSize: viewport)
        XCTAssertEqual(navigation, atLimit)
    }

    func testPanIsClampedToKeepTheImageCoveringTheViewport() {
        var navigation = CanvasNavigation()
        navigation.setZoom(4)
        navigation.pan(by: CGSize(width: 10_000, height: -10_000),
                       imageExtent: landscape, viewportSize: viewport)
        let transform = navigation.transform(imageExtent: landscape, viewportSize: viewport)

        XCTAssertEqual(transform.origin.x, 0, accuracy: 0.000_001)
        XCTAssertEqual(transform.origin.y, viewport.height - transform.imageSize.height,
                       accuracy: 0.000_001)
    }

    func testPanMovesTheImageInTheDirectionOfTheViewportDelta() {
        var navigation = CanvasNavigation()
        navigation.setZoom(4)
        let before = navigation.transform(imageExtent: landscape, viewportSize: viewport)

        let delta = CGSize(width: 24, height: 32)
        navigation.pan(by: delta, imageExtent: landscape, viewportSize: viewport)
        let after = navigation.transform(imageExtent: landscape, viewportSize: viewport)

        XCTAssertEqual(after.origin.x, before.origin.x + delta.width, accuracy: 0.000_001)
        XCTAssertEqual(after.origin.y, before.origin.y + delta.height, accuracy: 0.000_001)
    }

    func testInvalidZoomValuesAreSafeAndClamped() {
        var navigation = CanvasNavigation()
        navigation.setZoom(.infinity)
        XCTAssertEqual(navigation.zoom, 1)
        navigation.setZoom(.nan)
        XCTAssertEqual(navigation.zoom, 1)
        navigation.setZoom(-10)
        XCTAssertEqual(navigation.zoom, CanvasNavigation.minimumZoom)
        navigation.setZoom(100)
        XCTAssertEqual(navigation.zoom, CanvasNavigation.maximumZoom)

        let focalBeforeLimitGesture = navigation.focalPoint
        navigation.zoom(
            by: 2, at: CGPoint(x: 20, y: 30), imageExtent: landscape, viewportSize: viewport)
        XCTAssertEqual(navigation.zoom, CanvasNavigation.maximumZoom)
        XCTAssertEqual(navigation.focalPoint, focalBeforeLimitGesture)
    }

    func testZoomOutStopsAtFitWhenFitDoesNotEnlargeTheSource() {
        var navigation = CanvasNavigation()
        XCTAssertTrue(navigation.updateGeometry(imageExtent: landscape, viewportSize: viewport))

        navigation.setZoom(0.25)
        XCTAssertEqual(navigation.zoom, 1)
        XCTAssertEqual(navigation.transform(imageExtent: landscape, viewportSize: viewport).scale,
                       0.75, accuracy: 0.000_001)

        let atFit = navigation
        navigation.zoom(
            by: 0.1, at: CGPoint(x: 20, y: 30),
            imageExtent: landscape, viewportSize: viewport
        )
        XCTAssertEqual(navigation, atFit)
        XCTAssertEqual(navigation.zoomAccessibilityValue, "100% of Fit")
    }

    func testZoomOutStopsAtNativeScaleWhenFitWouldEnlargeTheSource() {
        let imageExtent = CGRect(x: 0, y: 0, width: 200, height: 100)
        let viewportSize = CGSize(width: 800, height: 600)
        var navigation = CanvasNavigation()
        XCTAssertTrue(navigation.updateGeometry(
            imageExtent: imageExtent, viewportSize: viewportSize
        ))

        navigation.setZoom(0.1)
        XCTAssertEqual(navigation.zoom, 0.25, accuracy: 0.000_001)
        XCTAssertEqual(navigation.rememberedZoom, 0.25)
        XCTAssertEqual(navigation.transform(
            imageExtent: imageExtent, viewportSize: viewportSize
        ).scale, 1, accuracy: 0.000_001)

        navigation.fit()
        navigation.toggleFitAndRememberedZoom()
        XCTAssertEqual(navigation.zoom, 0.25, accuracy: 0.000_001)
        XCTAssertEqual(navigation.transform(
            imageExtent: imageExtent, viewportSize: viewportSize
        ).scale, 1, accuracy: 0.000_001)

        var restored = CanvasNavigation(rememberedZoom: 0.1)
        restored.updateGeometry(imageExtent: imageExtent, viewportSize: viewportSize)
        XCTAssertEqual(restored.rememberedZoom, 0.25)
        restored.toggleFitAndRememberedZoom()
        XCTAssertEqual(restored.zoom, 0.25, accuracy: 0.000_001)
    }

    func testViewportAndSourceGeometryChangesClampActiveAndRememberedZoom() {
        var navigation = CanvasNavigation()
        let smallSource = CGRect(x: 0, y: 0, width: 200, height: 100)
        XCTAssertTrue(navigation.updateGeometry(
            imageExtent: smallSource, viewportSize: CGSize(width: 800, height: 600)
        ))
        navigation.setZoom(0.4)

        XCTAssertTrue(navigation.updateGeometry(
            imageExtent: smallSource, viewportSize: CGSize(width: 100, height: 60)
        ))
        XCTAssertEqual(navigation.zoom, 1, accuracy: 0.000_001)
        XCTAssertEqual(navigation.rememberedZoom, 1)

        let largerSource = CGRect(x: 0, y: 0, width: 200, height: 100)
        XCTAssertTrue(navigation.updateGeometry(
            imageExtent: CGRect(x: 0, y: 0, width: 50, height: 25),
            viewportSize: CGSize(width: 100, height: 60)
        ))
        navigation.setZoom(0.4)
        XCTAssertTrue(navigation.updateGeometry(
            imageExtent: largerSource, viewportSize: CGSize(width: 100, height: 60)
        ))
        XCTAssertEqual(navigation.zoom, 1, accuracy: 0.000_001)
        XCTAssertEqual(navigation.rememberedZoom, 1)
    }

    func testPointerZoomAtNativeLimitDoesNotPanOnFurtherZoomOut() {
        let imageExtent = CGRect(x: 0, y: 0, width: 200, height: 100)
        let viewportSize = CGSize(width: 400, height: 300)
        var navigation = CanvasNavigation()
        navigation.updateGeometry(imageExtent: imageExtent, viewportSize: viewportSize)
        navigation.setZoom(1)
        navigation.zoom(
            by: 0.1, at: CGPoint(x: 24, y: 36),
            imageExtent: imageExtent, viewportSize: viewportSize
        )

        XCTAssertEqual(navigation.zoom, 0.5, accuracy: 0.000_001)
        let atNativeLimit = navigation
        navigation.zoom(
            by: 0.5, at: CGPoint(x: 370, y: 250),
            imageExtent: imageExtent, viewportSize: viewportSize
        )
        XCTAssertEqual(navigation, atNativeLimit)
        let transform = navigation.transform(imageExtent: imageExtent, viewportSize: viewportSize)
        XCTAssertEqual(transform.scale, 1, accuracy: 0.000_001)
        XCTAssertEqual(transform.origin, CGPoint(x: 100, y: 100))
    }

    func testDoubleClickUsesDeterministicFallbackAndTogglesBackToFit() {
        var navigation = CanvasNavigation()

        navigation.toggleFitAndRememberedZoom()
        XCTAssertEqual(navigation.mode, .custom)
        XCTAssertEqual(navigation.zoom, CanvasNavigation.doubleClickFallbackZoom)
        XCTAssertEqual(navigation.rememberedZoom, CanvasNavigation.doubleClickFallbackZoom)

        navigation.toggleFitAndRememberedZoom()
        XCTAssertEqual(navigation.mode, .fit)
        XCTAssertEqual(navigation.zoom, 1)
        XCTAssertEqual(navigation.focalPoint, CanvasNavigation.center)
        XCTAssertEqual(navigation.rememberedZoom, CanvasNavigation.doubleClickFallbackZoom)

        navigation.toggleFitAndRememberedZoom()
        XCTAssertEqual(navigation.mode, .custom)
        XCTAssertEqual(navigation.zoom, CanvasNavigation.doubleClickFallbackZoom)
    }

    func testZoomAroundViewportPointKeepsTheImagePointStable() {
        var navigation = CanvasNavigation()
        let imageExtent = CGRect(origin: .zero, size: CGSize(width: 400, height: 200))
        let viewport = CGSize(width: 300, height: 200)
        let pointer = CGPoint(x: 75, y: 100)
        let before = navigation.transform(imageExtent: imageExtent, viewportSize: viewport)
        let imagePoint = CGPoint(
            x: (pointer.x - before.origin.x) / before.scale,
            y: (pointer.y - before.origin.y) / before.scale
        )

        navigation.zoom(
            by: 2, at: pointer, imageExtent: imageExtent, viewportSize: viewport)
        let after = navigation.transform(imageExtent: imageExtent, viewportSize: viewport)
        let projected = CGPoint(
            x: after.origin.x + imagePoint.x * after.scale,
            y: after.origin.y + imagePoint.y * after.scale
        )

        assertPoint(projected, equals: pointer)
        XCTAssertNotEqual(navigation.focalPoint, CanvasNavigation.center)
    }

    func testDoubleClickZoomUsesTheClickAsItsFocalPointAndResetsToFit() {
        var navigation = CanvasNavigation()
        let imageExtent = CGRect(origin: .zero, size: CGSize(width: 400, height: 200))
        let viewport = CGSize(width: 300, height: 200)
        let click = CGPoint(x: 75, y: 100)
        let before = navigation.transform(imageExtent: imageExtent, viewportSize: viewport)
        let imagePoint = CGPoint(
            x: (click.x - before.origin.x) / before.scale,
            y: (click.y - before.origin.y) / before.scale
        )

        navigation.toggleFitAndRememberedZoom(
            at: click, imageExtent: imageExtent, viewportSize: viewport)
        let zoomed = navigation.transform(imageExtent: imageExtent, viewportSize: viewport)
        assertPoint(
            CGPoint(
                x: zoomed.origin.x + imagePoint.x * zoomed.scale,
                y: zoomed.origin.y + imagePoint.y * zoomed.scale
            ),
            equals: click
        )

        navigation.toggleFitAndRememberedZoom(
            at: click, imageExtent: imageExtent, viewportSize: viewport)
        XCTAssertEqual(navigation.mode, .fit)
        XCTAssertEqual(navigation.focalPoint, CanvasNavigation.center)
    }

    func testFitAndFillRetainTheLastChosenZoom() {
        var navigation = CanvasNavigation()
        navigation.setZoom(4)

        navigation.fit()
        XCTAssertEqual(navigation.rememberedZoom, 4)
        navigation.toggleFitAndRememberedZoom()
        XCTAssertEqual(navigation.zoom, 4)

        navigation.fill()
        navigation.toggleFitAndRememberedZoom()
        XCTAssertEqual(navigation.mode, .fit)
        XCTAssertEqual(navigation.rememberedZoom, 4)
        navigation.toggleFitAndRememberedZoom()
        XCTAssertEqual(navigation.mode, .custom)
        XCTAssertEqual(navigation.zoom, 4)
    }

    func testRememberedZoomIsUpdatedByGestureAndClampedSafely() {
        var navigation = CanvasNavigation()
        navigation.multiplyZoom(by: 3)
        XCTAssertEqual(navigation.rememberedZoom, 3)

        navigation.fit()
        navigation.toggleFitAndRememberedZoom()
        XCTAssertEqual(navigation.zoom, 3)

        navigation.setZoom(100)
        XCTAssertEqual(navigation.rememberedZoom, CanvasNavigation.maximumZoom)
        navigation.fit()
        navigation.toggleFitAndRememberedZoom()
        XCTAssertEqual(navigation.zoom, CanvasNavigation.maximumZoom)

        let clamped = CanvasNavigation(rememberedZoom: .infinity)
        XCTAssertEqual(clamped.rememberedZoom, 1)
        XCTAssertEqual(CanvasNavigation(rememberedZoom: -10).rememberedZoom,
                       CanvasNavigation.minimumZoom)
    }

    func testFocalPointSurvivesViewportResize() {
        var navigation = CanvasNavigation()
        navigation.setZoom(3)
        navigation.pan(by: CGSize(width: -40, height: 25),
                       imageExtent: landscape, viewportSize: viewport)
        let before = navigation.transform(imageExtent: landscape, viewportSize: viewport)
        let resized = navigation.transform(
            imageExtent: landscape, viewportSize: CGSize(width: 500, height: 240)
        )

        XCTAssertNotEqual(before.origin, resized.origin)
        XCTAssertGreaterThanOrEqual(resized.origin.x, 500 - resized.imageSize.width)
        XCTAssertLessThanOrEqual(resized.origin.x, 0)
    }

    func testRenderResolutionGrowsWithZoomButNeverRequestsMoreThanNativeExtent() {
        var navigation = CanvasNavigation()
        XCTAssertEqual(
            navigation.renderResolutionMultiplier(imageExtent: landscape.size, viewportSize: viewport),
            1,
            accuracy: 0.000_001
        )
        navigation.setZoom(4)
        let multiplier = navigation.renderResolutionMultiplier(
            imageExtent: landscape.size, viewportSize: viewport
        )
        XCTAssertEqual(multiplier, 4, accuracy: 0.000_001)

        navigation.setZoom(100)
        XCTAssertLessThanOrEqual(
            navigation.renderResolutionMultiplier(imageExtent: landscape.size, viewportSize: viewport),
            CanvasNavigation.maximumZoom
        )
    }

    func testMaskTransformRoundTripsOrientedPortraitAndBottomLeftCrop() {
        // ImageDecoder supplies the oriented size, so an EXIF-6 landscape source is represented
        // here as its upright portrait extent. The persisted crop is intentionally bottom-left;
        // mask points use upper-left coordinates.
        let sourceSize = CGSize(width: 300, height: 500)
        let crop = CropAdjustments(
            normalizedRect: CGRect(x: 0.1, y: 0.2, width: 0.7, height: 0.5)
        )
        var navigation = CanvasNavigation()
        navigation.fill()
        navigation.setZoom(2.25)
        navigation.pan(by: CGSize(width: -70, height: 35),
                       imageExtent: CGRect(origin: .zero, size: sourceSize),
                       viewportSize: CGSize(width: 420, height: 280))
        let transform = CanvasMaskTransform(
            sourceSize: sourceSize, crop: crop, navigation: navigation,
            viewportSize: CGSize(width: 420, height: 280), backingScale: 2
        )

        for point in [CGPoint(x: 0.1, y: 0.3), CGPoint(x: 0.45, y: 0.55), CGPoint(x: 0.8, y: 0.8)] {
            let viewportPoint = try! XCTUnwrap(transform.viewportPoint(forSourceNormalized: point))
            let roundTrip = try! XCTUnwrap(transform.sourceNormalizedPoint(forViewport: viewportPoint))
            XCTAssertEqual(roundTrip.x, point.x, accuracy: 0.000_001)
            XCTAssertEqual(roundTrip.y, point.y, accuracy: 0.000_001)
        }
        assertPoint(transform.cropRect.origin, equals: CGPoint(x: 0.1, y: 0.3))
        XCTAssertEqual(transform.cropRect.width, 0.7, accuracy: 0.000_001)
        XCTAssertEqual(transform.cropRect.height, 0.5, accuracy: 0.000_001)
    }

    func testMaskTransformIsRetinaScaleInvariant() throws {
        let sourceSize = CGSize(width: 1600, height: 900)
        var navigation = CanvasNavigation()
        navigation.setZoom(1.75)
        navigation.pan(by: CGSize(width: -90, height: 28),
                       imageExtent: CGRect(origin: .zero, size: sourceSize),
                       viewportSize: CGSize(width: 500, height: 320))
        let oneX = CanvasMaskTransform(
            sourceSize: sourceSize, navigation: navigation,
            viewportSize: CGSize(width: 500, height: 320), backingScale: 1
        )
        let twoX = CanvasMaskTransform(
            sourceSize: sourceSize, navigation: navigation,
            viewportSize: CGSize(width: 500, height: 320), backingScale: 2
        )
        let sourcePoint = CGPoint(x: 0.73, y: 0.18)
        let onePoint = try XCTUnwrap(oneX.viewportPoint(forSourceNormalized: sourcePoint))
        let twoPoint = try XCTUnwrap(twoX.viewportPoint(forSourceNormalized: sourcePoint))
        XCTAssertEqual(onePoint.x, twoPoint.x, accuracy: 0.000_001)
        XCTAssertEqual(onePoint.y, twoPoint.y, accuracy: 0.000_001)
        assertPoint(try XCTUnwrap(twoX.sourceNormalizedPoint(forViewport: twoPoint)), equals: sourcePoint)
    }

    func testMaskTransformConvertsViewportDeltaWithoutCropOrBackingAmplification() throws {
        let sourceSize = CGSize(width: 2400, height: 1200)
        let crop = CropAdjustments(
            normalizedRect: CGRect(x: 0.15, y: 0.2, width: 0.65, height: 0.5)
        )
        var navigation = CanvasNavigation()
        navigation.fill()
        navigation.setZoom(3)
        navigation.pan(
            by: CGSize(width: -180, height: 44),
            imageExtent: CGRect(origin: .zero, size: sourceSize),
            viewportSize: CGSize(width: 640, height: 420)
        )
        let transform = CanvasMaskTransform(
            sourceSize: sourceSize, crop: crop, navigation: navigation,
            viewportSize: CGSize(width: 640, height: 420), backingScale: 2
        )
        let center = CGPoint(x: 0.52, y: 0.58)
        let start = try XCTUnwrap(transform.viewportPoint(forSourceNormalized: center))
        let viewportDelta = CGSize(width: 10, height: -6)
        let normalizedDelta = try XCTUnwrap(
            transform.sourceNormalizedDelta(forViewportDelta: viewportDelta)
        )
        let moved = CGPoint(x: center.x + normalizedDelta.x, y: center.y + normalizedDelta.y)
        let movedViewport = try XCTUnwrap(transform.viewportPoint(forSourceNormalized: moved))

        XCTAssertEqual(movedViewport.x - start.x, viewportDelta.width, accuracy: 0.000_001)
        XCTAssertEqual(movedViewport.y - start.y, viewportDelta.height, accuracy: 0.000_001)
        XCTAssertEqual(
            normalizedDelta.x,
            viewportDelta.width * 2 / transform.canvasTransform.scale / sourceSize.width,
            accuracy: 0.000_000_001
        )
        XCTAssertEqual(
            normalizedDelta.y,
            viewportDelta.height * 2 / transform.canvasTransform.scale / sourceSize.height,
            accuracy: 0.000_000_001
        )
    }

    func testMaskTransformFollowsFitFillZoomPanAndWindowResize() throws {
        let sourceSize = CGSize(width: 1200, height: 800)
        let sourcePoint = CGPoint(x: 0.25, y: 0.65)
        var navigation = CanvasNavigation()
        let fit = CanvasMaskTransform(
            sourceSize: sourceSize, navigation: navigation,
            viewportSize: CGSize(width: 600, height: 400)
        )
        let fitPoint = try XCTUnwrap(fit.viewportPoint(forSourceNormalized: sourcePoint))
        assertPoint(fitPoint, equals: CGPoint(x: 150, y: 260))

        navigation.fill()
        navigation.setZoom(2)
        navigation.pan(by: CGSize(width: -120, height: 40),
                       imageExtent: CGRect(origin: .zero, size: sourceSize),
                       viewportSize: CGSize(width: 600, height: 400))
        let zoomed = CanvasMaskTransform(
            sourceSize: sourceSize, navigation: navigation,
            viewportSize: CGSize(width: 600, height: 400)
        )
        let zoomedPoint = try XCTUnwrap(zoomed.viewportPoint(forSourceNormalized: sourcePoint))
        XCTAssertNotEqual(zoomedPoint, fitPoint)
        assertPoint(try XCTUnwrap(zoomed.sourceNormalizedPoint(forViewport: zoomedPoint)), equals: sourcePoint)

        let resized = CanvasMaskTransform(
            sourceSize: sourceSize, navigation: navigation,
            viewportSize: CGSize(width: 900, height: 540)
        )
        let resizedPoint = try XCTUnwrap(resized.viewportPoint(forSourceNormalized: sourcePoint))
        assertPoint(try XCTUnwrap(resized.sourceNormalizedPoint(forViewport: resizedPoint)), equals: sourcePoint)
    }
}

@MainActor
final class CanvasObservationTests: TempDirectoryTestCase {
    private func applyPresentationNavigation(_ viewModel: AppViewModel) {
        viewModel.setCanvasZoom(2)
        viewModel.zoomCanvas(by: 0.5)
        viewModel.fillCanvas()
        viewModel.fitCanvas()
        viewModel.toggleCanvasZoom()
        viewModel.resetCanvas()
        viewModel.toggleCanvasZoom()
        viewModel.fitCanvas()
        viewModel.beginCanvasInteraction()
        viewModel.setCanvasZoom(3)
        viewModel.zoomCanvas(by: 0.5)
        viewModel.endCanvasInteraction()
    }

    private func waitUntil(
        _ description: String, timeout: TimeInterval = 5,
        _ condition: @escaping @MainActor () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() > deadline {
                throw TestSynchronizationError.timedOut(
                    description, "condition did not become true")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private func nextROIRequest(
        from fake: FakeRenderEngine, after count: Int,
        matching navigation: CanvasNavigation
    ) async throws -> FakeRenderEngine.Request {
        try await waitUntil("the next viewport ROI request") {
            (await fake.previewRequests).dropFirst(count).contains {
                $0.sourceROI != nil && $0.presentationNavigation == navigation
            }
        }
        let requests = await fake.previewRequests
        return try XCTUnwrap(
            requests.dropFirst(count).first {
                $0.sourceROI != nil && $0.presentationNavigation == navigation
            })
    }

    private func assertContains(
        _ roi: CGRect, _ visible: CGRect,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let epsilon: CGFloat = 0.01
        XCTAssertLessThanOrEqual(roi.minX, visible.minX + epsilon, file: file, line: line)
        XCTAssertLessThanOrEqual(roi.minY, visible.minY + epsilon, file: file, line: line)
        XCTAssertGreaterThanOrEqual(roi.maxX + epsilon, visible.maxX, file: file, line: line)
        XCTAssertGreaterThanOrEqual(roi.maxY + epsilon, visible.maxY, file: file, line: line)
    }

    func testPointerZoomAnchorsAgainstTheStraightenedPresentationExtent() async throws {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        let imageURL = try Fixtures.writeGradientPNG(
            width: 100, height: 80, named: "straight-zoom.png", in: tempDirectory
        )
        viewModel.openImage(url: imageURL)
        let deadline = Date().addingTimeInterval(5)
        while viewModel.sourceImage == nil {
            if Date() > deadline {
                XCTFail("timed out waiting for the image to load")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        viewModel.updateDocument { $0.crop = CropAdjustments(straightenAngle: 20) }

        // The presented image is the straighten-enlarged frame, not the oriented source size.
        let extent = CGRect(
            origin: .zero,
            size: RenderPipeline.geometryExtent(
                of: viewModel.sourceSize, for: viewModel.document.crop))
        XCTAssertNotEqual(extent.size, viewModel.sourceSize)

        let viewport = CGSize(width: 80, height: 60)
        let pointer = CGPoint(x: 15, y: 50)
        let before = viewModel.canvasNavigation.transform(
            imageExtent: extent, viewportSize: viewport)
        let imagePoint = CGPoint(
            x: (pointer.x - before.origin.x) / before.scale,
            y: (pointer.y - before.origin.y) / before.scale
        )

        viewModel.zoomCanvas(by: 3, at: pointer, viewportSize: viewport)
        let after = viewModel.canvasNavigation.transform(
            imageExtent: extent, viewportSize: viewport)
        XCTAssertEqual(
            after.origin.x + imagePoint.x * after.scale, pointer.x, accuracy: 0.000_001)
        XCTAssertEqual(
            after.origin.y + imagePoint.y * after.scale, pointer.y, accuracy: 0.000_001)
    }

    func testPanCanvasPreservesPointerDirectionOnBothAxes() async throws {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        let imageURL = try Fixtures.writeGradientPNG(
            width: 100, height: 80, named: "pan.png", in: tempDirectory
        )
        viewModel.openImage(url: imageURL)
        let deadline = Date().addingTimeInterval(5)
        while viewModel.sourceImage == nil {
            if Date() > deadline {
                XCTFail("timed out waiting for the image to load")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        viewModel.setCanvasZoom(4)

        let viewport = CGSize(width: 80, height: 60)
        let before = viewModel.canvasNavigation.transform(
            imageExtent: CGRect(origin: .zero, size: viewModel.sourceSize),
            viewportSize: viewport
        )

        let delta = CGSize(width: 10, height: 12)
        viewModel.panCanvas(by: delta, viewportSize: viewport)
        let after = viewModel.canvasNavigation.transform(
            imageExtent: CGRect(origin: .zero, size: viewModel.sourceSize),
            viewportSize: viewport
        )

        XCTAssertEqual(after.origin.x, before.origin.x + delta.width, accuracy: 0.000_001)
        XCTAssertEqual(after.origin.y, before.origin.y + delta.height, accuracy: 0.000_001)
    }

    func testPanAtDeepZoomRequestsROIsThatCoverEveryViewportEdge() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        let imageURL = try Fixtures.writeGradientPNG(
            width: 100, height: 80, named: "deep-pan.png", in: tempDirectory
        )
        viewModel.openImage(url: imageURL)
        try await waitUntil("the image to load") { viewModel.sourceImage != nil }

        let viewport = CGSize(width: 80, height: 60)
        viewModel.updatePreviewBackingSize(viewport)
        for zoom in [4.0, 8.0, CanvasNavigation.maximumZoom] {
            let beforeZoom = await fake.previewRequests.count
            viewModel.setCanvasZoom(zoom)
            _ = try await nextROIRequest(
                from: fake, after: beforeZoom, matching: viewModel.canvasNavigation
            )

            viewModel.beginCanvasInteraction()
            let edgeDeltas = [
                CGSize(width: 10_000, height: 10_000),   // top-left
                CGSize(width: -10_000, height: 0),       // top-right
                CGSize(width: 0, height: -10_000),       // bottom-right
                CGSize(width: 10_000, height: 0),        // bottom-left
            ]
            for delta in edgeDeltas {
                let before = await fake.previewRequests.count
                viewModel.panCanvas(by: delta, viewportSize: viewport)
                let request = try await nextROIRequest(
                    from: fake, after: before, matching: viewModel.canvasNavigation
                )
                let plan = viewModel.resolutionPlan(
                    for: viewModel.document, nativeExtent: viewModel.sourceSize,
                    viewportSize: viewport, surface: .mainPreview
                )
                assertContains(
                    try XCTUnwrap(request.sourceROI), plan.visibleSourceRect,
                    file: #filePath, line: #line
                )
            }
            viewModel.endCanvasInteraction()
        }
    }

    func testEditTriggeredPreviewKeepsThePannedFocalPoint() async throws {
        let fake = FakeRenderEngine()
        let viewModel = makeAppViewModel(engine: fake)
        let imageURL = try Fixtures.writeGradientPNG(
            width: 100, height: 80, named: "edit-pan.png", in: tempDirectory
        )
        viewModel.openImage(url: imageURL)
        try await waitUntil("the image to load") { viewModel.sourceImage != nil }

        let viewport = CGSize(width: 80, height: 60)
        viewModel.updatePreviewBackingSize(viewport)
        viewModel.setCanvasZoom(8)
        _ = try await nextROIRequest(
            from: fake, after: 0, matching: viewModel.canvasNavigation
        )
        viewModel.panCanvas(by: CGSize(width: -12, height: 9), viewportSize: viewport)
        let focalBeforeEdit = viewModel.canvasNavigation.focalPoint

        let beforeEdit = await fake.previewRequests.count
        viewModel.setToneCurvePoint(
            LightCurvePoint(input: 0.5, output: 0.5), output: 0.8
        )
        try await waitUntil("the tone-curve preview") {
            (await fake.previewRequests).dropFirst(beforeEdit).contains {
                $0.document.light.toneCurve.value(at: 0.5) == 0.8
            }
        }

        XCTAssertEqual(viewModel.canvasNavigation.focalPoint, focalBeforeEdit)
        let renderRequests = await fake.renderRequests
        let request = try XCTUnwrap(renderRequests.last {
            $0.document.light.toneCurve.value(at: 0.5) == 0.8
        })
        XCTAssertEqual(
            request.presentationNavigation, viewModel.canvasNavigation,
            "an edit-triggered ROI must be planned for the current pan"
        )
    }

    func testHighFrequencyCanvasAndCropUpdatesBypassBroadModelPublisher() {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        viewModel.sourceImage = CIImage(color: .gray).cropped(
            to: CGRect(x: 0, y: 0, width: 100, height: 80)
        )

        let probe = RootChangeProbe(viewModel)
        let inspectorChanges = OSAllocatedUnfairLock(initialState: 0)

        // A wheel/pinch update is presentation-only and must not fan out through AppViewModel.
        // CanvasInteractionState is @Observable (KRMA-521): assert the value changed locally
        // while the broad model publisher stayed silent.
        let zoomBefore = viewModel.canvasState.navigation.zoom
        viewModel.setCanvasZoom(2)
        XCTAssertEqual(probe.count, 0)
        XCTAssertNotEqual(viewModel.canvasState.navigation.zoom, zoomBefore)
        XCTAssertEqual(viewModel.canvasState.navigation.zoom, 2)

        // Crop-handle movement has the same contract. The opening transition may update status,
        // so begin first and measure only the pointer-frequency draft mutation.
        viewModel.beginCrop()
        probe.reset()
        viewModel.updateCropDraft(CGRect(x: 0.1, y: 0.1, width: 0.7, height: 0.7))
        XCTAssertEqual(probe.count, 0)
        XCTAssertNotNil(viewModel.canvasState.cropDraft)

        // Inspector chrome is independently observable and is not forwarded through the broad
        // model publisher either.
        probe.reset()
        withObservationTracking {
            _ = viewModel.inspectorState.tab
        } onChange: {
            inspectorChanges.withLock { $0 += 1 }
        }
        viewModel.inspectorState.tab = .effects
        XCTAssertEqual(probe.count, 0)
        XCTAssertGreaterThan(inspectorChanges.withLock { $0 }, 0)
    }

    /// The presenter reports geometry on every draw. Notifying for an unchanged report invalidates
    /// the canvas, which draws again, so the app never goes idle and iOS controls drop touches.
    func testUnchangedCanvasGeometryDoesNotInvalidateObservers() {
        let state = CanvasInteractionState()
        let extent = CGRect(x: 0, y: 0, width: 100, height: 80)
        let viewport = CGSize(width: 400, height: 400)
        XCTAssertTrue(state.updateCanvasGeometry(imageExtent: extent, viewportSize: viewport))

        let changes = OSAllocatedUnfairLock(initialState: 0)
        withObservationTracking {
            _ = state.navigation
        } onChange: {
            changes.withLock { $0 += 1 }
        }
        XCTAssertFalse(state.updateCanvasGeometry(imageExtent: extent, viewportSize: viewport))
        XCTAssertEqual(changes.withLock { $0 }, 0)

        XCTAssertTrue(
            state.updateCanvasGeometry(
                imageExtent: extent, viewportSize: CGSize(width: 50, height: 50)))
        XCTAssertEqual(changes.withLock { $0 }, 1)
    }

    func testSourceResetClearsNavigationAndCropTransientState() {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        viewModel.sourceImage = CIImage(color: .gray).cropped(
            to: CGRect(x: 0, y: 0, width: 100, height: 80)
        )
        viewModel.setCanvasZoom(3)
        viewModel.beginCrop()
        viewModel.updateCropDraft(CGRect(x: 0.2, y: 0.2, width: 0.5, height: 0.5))

        viewModel.canvasState.resetForSource()

        XCTAssertEqual(viewModel.canvasState.navigation, CanvasNavigation())
        XCTAssertFalse(viewModel.canvasState.isCropToolActive)
        XCTAssertNil(viewModel.canvasState.cropDraft)
    }

    func testCanvasDoubleClickToggleIsPresentationOnly() {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        let document = viewModel.document

        viewModel.toggleCanvasZoom()
        XCTAssertEqual(viewModel.canvasNavigation.mode, .custom)
        XCTAssertEqual(viewModel.canvasNavigation.zoom, CanvasNavigation.doubleClickFallbackZoom)
        XCTAssertEqual(viewModel.document, document)

        viewModel.toggleCanvasZoom()
        XCTAssertEqual(viewModel.canvasNavigation.mode, .fit)
        XCTAssertEqual(viewModel.document, document)
    }

    func testCanvasNavigationLeavesEmptyHistoryAndRedoStateUnchanged() {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        let document = viewModel.document

        applyPresentationNavigation(viewModel)

        XCTAssertEqual(viewModel.document, document)
        XCTAssertEqual(viewModel.undoDepth, 0)
        XCTAssertFalse(viewModel.canUndo)
        XCTAssertFalse(viewModel.canRedo)
    }

    func testZoomFollowedByPersistentEditCreatesOneUndoEntry() {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        let original = viewModel.document

        applyPresentationNavigation(viewModel)
        viewModel.updateDocument { $0.light.exposure = 0.75 }
        let edited = viewModel.document

        XCTAssertEqual(viewModel.undoDepth, 1)
        XCTAssertTrue(viewModel.canUndo)
        XCTAssertFalse(viewModel.canRedo)

        viewModel.undo()
        XCTAssertEqual(viewModel.document, original)
        XCTAssertFalse(viewModel.canUndo)
        XCTAssertTrue(viewModel.canRedo)

        applyPresentationNavigation(viewModel)
        XCTAssertEqual(viewModel.undoDepth, 0)
        XCTAssertFalse(viewModel.canUndo)
        XCTAssertTrue(viewModel.canRedo)

        viewModel.redo()
        XCTAssertEqual(viewModel.document, edited)
        XCTAssertTrue(viewModel.canUndo)
        XCTAssertFalse(viewModel.canRedo)
    }
}

/// Which touch gesture owns a finger on the photo canvas.
final class CanvasTouchArbiterTests: XCTestCase {
    private let start = CGPoint(x: 100, y: 100)
    private let leftward = CGSize(width: -80, height: 10)

    func testHorizontalDragOnAFittedPhotoStepsToTheNeighbour() {
        var arbiter = CanvasTouchArbiter()
        XCTAssertNil(arbiter.dragChanged(start: start, translation: leftward, zoom: 1))
        XCTAssertEqual(arbiter.dragEnded(translation: leftward, zoom: 1, swipeAllowed: true), 1)

        let rightward = CGSize(width: 80, height: 10)
        XCTAssertNil(arbiter.dragChanged(start: start, translation: rightward, zoom: 1))
        XCTAssertEqual(arbiter.dragEnded(translation: rightward, zoom: 1, swipeAllowed: true), -1)
    }

    func testShortVerticalOrToolOwnedDragsDoNotNavigate() {
        var arbiter = CanvasTouchArbiter()
        for translation in [CGSize(width: -30, height: 0), CGSize(width: -80, height: 70)] {
            XCTAssertNil(arbiter.dragChanged(start: start, translation: translation, zoom: 1))
            XCTAssertNil(arbiter.dragEnded(translation: translation, zoom: 1, swipeAllowed: true))
        }
        XCTAssertNil(arbiter.dragChanged(start: start, translation: leftward, zoom: 1))
        XCTAssertNil(arbiter.dragEnded(translation: leftward, zoom: 1, swipeAllowed: false))
    }

    func testAHeldTouchNeitherPansNorNavigatesUntilItLifts() {
        var arbiter = CanvasTouchArbiter()
        XCTAssertTrue(arbiter.holdBegan())
        XCTAssertNil(arbiter.dragChanged(start: start, translation: leftward, zoom: 2))
        XCTAssertNil(arbiter.dragEnded(translation: leftward, zoom: 1, swipeAllowed: true))
        arbiter.holdEnded()

        XCTAssertNil(arbiter.dragChanged(start: start, translation: leftward, zoom: 1))
        XCTAssertEqual(arbiter.dragEnded(translation: leftward, zoom: 1, swipeAllowed: true), 1)
    }

    func testAPanOrPinchThatStartedFirstRefusesTheHold() {
        var panning = CanvasTouchArbiter()
        XCTAssertNotNil(panning.dragChanged(start: start, translation: leftward, zoom: 2))
        XCTAssertFalse(panning.holdBegan())
        // A cancelled pan reports no end and must not refuse the next touch.
        panning.dragCancelled()
        XCTAssertTrue(panning.holdBegan())

        var pinching = CanvasTouchArbiter()
        _ = pinching.pinchChanged(magnification: 1.2)
        XCTAssertFalse(pinching.holdBegan())
        pinching.pinchEnded()
        XCTAssertTrue(pinching.holdBegan())
    }

    func testAZoomedPhotoPansByEachSampleAndNeverNavigates() {
        var arbiter = CanvasTouchArbiter()
        XCTAssertEqual(
            arbiter.dragChanged(start: start, translation: CGSize(width: -10, height: 4), zoom: 2),
            CGSize(width: -10, height: 4))
        XCTAssertEqual(
            arbiter.dragChanged(start: start, translation: leftward, zoom: 2),
            CGSize(width: -70, height: 6))
        XCTAssertNil(arbiter.dragEnded(translation: leftward, zoom: 2, swipeAllowed: true))
    }

    func testAPinchOwnsTheDragWhicheverGestureEndsFirst() {
        var pinchFirst = CanvasTouchArbiter()
        XCTAssertNil(pinchFirst.dragChanged(start: start, translation: .zero, zoom: 1))
        _ = pinchFirst.pinchChanged(magnification: 0.8)
        XCTAssertNil(pinchFirst.dragChanged(start: start, translation: leftward, zoom: 1))
        pinchFirst.pinchEnded()
        XCTAssertNil(pinchFirst.dragEnded(translation: leftward, zoom: 1, swipeAllowed: true))

        var dragFirst = CanvasTouchArbiter()
        _ = dragFirst.pinchChanged(magnification: 0.8)
        XCTAssertNil(dragFirst.dragChanged(start: start, translation: leftward, zoom: 1))
        XCTAssertNil(dragFirst.dragEnded(translation: leftward, zoom: 1, swipeAllowed: true))
    }

    func testAPinchDoesNotBlockTheNextSwipeAndPanResumesWithoutAJump() {
        var arbiter = CanvasTouchArbiter()
        _ = arbiter.pinchChanged(magnification: 2)
        XCTAssertNil(arbiter.dragChanged(start: start, translation: leftward, zoom: 2))
        arbiter.pinchEnded()
        XCTAssertEqual(
            arbiter.dragChanged(start: start, translation: CGSize(width: -85, height: 10), zoom: 2),
            CGSize(width: -5, height: 0))

        // A cancelled drag reports no end; the next one starts clean.
        let next = CGPoint(x: 200, y: 100)
        XCTAssertNil(arbiter.dragChanged(start: next, translation: leftward, zoom: 1))
        XCTAssertEqual(arbiter.dragEnded(translation: leftward, zoom: 1, swipeAllowed: true), 1)
    }

    func testPinchFactorsAreRelativeToThePreviousSample() {
        var arbiter = CanvasTouchArbiter()
        XCTAssertEqual(arbiter.pinchChanged(magnification: 2), 2, accuracy: 0.000_001)
        XCTAssertEqual(arbiter.pinchChanged(magnification: 3), 1.5, accuracy: 0.000_001)
        arbiter.pinchEnded()
        XCTAssertEqual(arbiter.pinchChanged(magnification: 0.5), 0.5, accuracy: 0.000_001)
    }
}
