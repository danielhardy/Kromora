import CoreGraphics
import XCTest
@testable import KromoraKit

final class CanvasViewportGeometryTests: XCTestCase {
    func testVisibleViewportUsesTheDrawablesBackingScaleWithoutMovingItsOrigin() {
        let geometry = CanvasViewportGeometry(
            surfaceSize: CGSize(width: 900, height: 700),
            viewportSize: CGSize(width: 900, height: 570))
        XCTAssertEqual(geometry.viewportSize, CGSize(width: 900, height: 570))
        XCTAssertEqual(
            geometry.backingSize(drawableSize: CGSize(width: 1800, height: 1400)),
            CGSize(width: 1800, height: 1140))
        XCTAssertEqual(
            geometry.backingSize(drawableSize: CGSize(width: 900, height: 700)),
            geometry.viewportSize)
    }

    func testViewportClampsToTheSurfaceAndMissingViewportUsesAllOfIt() {
        let size = CGSize(width: 320, height: 240)
        XCTAssertEqual(CanvasViewportGeometry(surfaceSize: size, viewportSize: nil).viewportSize, size)
        XCTAssertEqual(
            CanvasViewportGeometry(surfaceSize: size, viewportSize: CGSize(width: 500, height: -20)).viewportSize,
            CGSize(width: 320, height: 1))
        XCTAssertEqual(
            CanvasViewportGeometry(surfaceSize: size, viewportSize: CGSize(width: CGFloat.nan, height: CGFloat.infinity)).viewportSize,
            size)
        XCTAssertEqual(
            CanvasViewportGeometry(surfaceSize: .zero, viewportSize: size).backingSize(drawableSize: size),
            .zero)
    }

    func testWhiteBalancePointMappingCoversPhotoEdgesAndRejectsTouchesBeyondThem() {
        let extent = CGRect(x: 0, y: 0, width: 120, height: 80)
        // Fit is scale 2 with the photo letterboxed from y = 40 to y = 200.
        let viewport = CGSize(width: 240, height: 240)
        func map(_ x: CGFloat, _ y: CGFloat) -> CGPoint? {
            WhiteBalanceSampleMapping.normalizedPoint(
                at: CGPoint(x: x, y: y), virtualExtent: extent, layoutExtent: extent,
                viewportSize: viewport, navigation: CanvasNavigation())
        }

        XCTAssertEqual(map(0, 40), CGPoint(x: 0, y: 0))
        XCTAssertEqual(map(120, 120), CGPoint(x: 0.5, y: 0.5))
        XCTAssertEqual(map(240, 200), CGPoint(x: 1, y: 1))
        XCTAssertNil(map(120, 39), "The letterbox above the photo is not a sample.")
        XCTAssertNil(map(120, 201), "The letterbox below the photo is not a sample.")
    }

    func testWhiteBalancePointMappingTracksOrientationCropZoomAndResize() {
        let cases: [(virtual: CGRect, layout: CGRect, viewport: CGSize)] = [
            (
                CGRect(x: 0, y: 0, width: 120, height: 80),
                CGRect(x: 18, y: 12, width: 84, height: 56),
                CGSize(width: 360, height: 240)
            ),
            (
                CGRect(x: 0, y: 0, width: 80, height: 120),
                CGRect(x: 12, y: 18, width: 56, height: 84),
                CGSize(width: 240, height: 360)
            ),
            (
                CGRect(x: 0, y: 0, width: 120, height: 80),
                CGRect(x: 18, y: 12, width: 84, height: 56),
                CGSize(width: 500, height: 300)
            ),
        ]

        for (index, value) in cases.enumerated() {
            var navigation = CanvasNavigation()
            navigation.updateGeometry(imageExtent: value.virtual, viewportSize: value.viewport)
            if index == 2 { navigation.setZoom(2.25) }
            let transform = navigation.transform(
                imageExtent: value.virtual, viewportSize: value.viewport)
            let expected = CGPoint(x: 0.3, y: 0.7)
            let viewportPoint = CGPoint(
                x: transform.origin.x
                    + (value.layout.minX - value.virtual.minX + expected.x * value.layout.width)
                        * transform.scale,
                y: transform.origin.y
                    + (value.virtual.maxY - value.layout.maxY + expected.y * value.layout.height)
                        * transform.scale
            )

            let mapped = WhiteBalanceSampleMapping.normalizedPoint(
                    at: viewportPoint, virtualExtent: value.virtual,
                    layoutExtent: value.layout, viewportSize: value.viewport,
                    navigation: navigation
                )
            XCTAssertEqual(mapped?.x ?? .nan, expected.x, accuracy: 1e-12)
            XCTAssertEqual(
                mapped?.y ?? .nan, expected.y, accuracy: 1e-12,
                "Sample point should resolve to the same crop-relative source point in case \(index)."
            )
        }
    }
}
