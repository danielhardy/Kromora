import AppKit
import CoreGraphics
import Metal
import XCTest

@testable import KromoraKit

/// Pins what a zoomed, partial ROI frame shows at the viewport it covers (KRMA-1286).
///
/// These run a real `RenderEngine` ROI render, publish it through `PreviewSurface`, and read the
/// retained Metal texture back at a fractional-size viewport. Two properties are checked against
/// the complete frame rendered at the same navigation:
///
/// - **No canvas at the edges.** An opaque photo must cover every perimeter pixel. A partially
///   covered boundary texel, or a fractional layout that does not match the raster, shows the
///   canvas through the edge as a band.
/// - **Registration.** A ROI frame and the complete frame must agree pixel for pixel, so swapping
///   one for the other cannot move the image.
@MainActor
final class CanvasROIEdgeCoverageTests: TempDirectoryTestCase {
    private let native = CGSize(width: 1_000, height: 600)
    /// Both sizes are whole backing pixels, but a fractional fit scale makes the visible ROI
    /// fractional, which is the case the boundary texels depend on.
    private let viewports = [CGSize(width: 300, height: 200), CGSize(width: 301, height: 201)]

    /// A solid, saturated, opaque photo. Any perimeter pixel that is not this color is a blend
    /// with the canvas or a transparent texel, which is the defect under test.
    private static let photoColor = (r: 50, g: 110, b: 190)

    private struct Readback {
        let width: Int
        let height: Int
        let bytes: [UInt8]

        /// Red, green, blue, alpha at a pixel.
        func pixel(x: Int, y: Int) -> (r: Int, g: Int, b: Int, a: Int) {
            let offset = (y * width + x) * 4
            return (Int(bytes[offset + 2]), Int(bytes[offset + 1]), Int(bytes[offset]), Int(bytes[offset + 3]))
        }
    }

    /// Writes an opaque PNG at the native size from `pattern`.
    private func writePhoto(
        named name: String, size: CGSize? = nil, pattern: (Int, Int) -> (Int, Int, Int)
    ) throws -> URL {
        let width = Int((size ?? native).width)
        let height = Int((size ?? native).height)
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let (r, g, b) = pattern(x, y)
                let offset = (y * width + x) * 4
                pixels[offset] = UInt8(r)
                pixels[offset + 1] = UInt8(g)
                pixels[offset + 2] = UInt8(b)
                pixels[offset + 3] = 255
            }
        }
        let provider = try XCTUnwrap(CGDataProvider(data: Data(pixels) as CFData))
        let image = try XCTUnwrap(
            CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: width * 4, space: WorkingSpace.current.cgColorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false,
                intent: .defaultIntent))
        return try Fixtures.writePNG(image, named: name, in: tempDirectory)
    }

    private func solidPhoto() throws -> URL {
        try writePhoto(named: "roi-solid.png") { _, _ in
            (Self.photoColor.r, Self.photoColor.g, Self.photoColor.b)
        }
    }

    private func waitForPresentationTexture(_ surface: PreviewSurface) async throws -> MTLTexture {
        for _ in 0..<500 {
            if let texture = surface.presentationTexture { return texture }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        return try XCTUnwrap(surface.presentationTexture, "presentation texture did not complete")
    }

    /// Where the viewport is pointed. Each non-center case is a pan large enough to clamp at an edge.
    private enum Focus: CaseIterable {
        case center, leftEdge, rightEdge, topEdge, bottomEdge

        var delta: CGSize {
            let far: CGFloat = 1_000_000
            switch self {
            case .center: return .zero
            case .leftEdge: return CGSize(width: far, height: 0)
            case .rightEdge: return CGSize(width: -far, height: 0)
            case .topEdge: return CGSize(width: 0, height: far)
            case .bottomEdge: return CGSize(width: 0, height: -far)
            }
        }
    }

    /// Renders the ROI or complete frame at `zoom` and `focus`, publishes it, and reads the
    /// retained texture back at `viewport`.
    private func readback(
        photo: URL, size: CGSize? = nil, zoom: CGFloat, viewport: CGSize, focus: Focus,
        completeFrame: Bool
    ) async throws -> Readback {
        let native = size ?? self.native
        var navigation = CanvasNavigation()
        let extent = CGRect(origin: .zero, size: native)
        navigation.updateGeometry(imageExtent: extent, viewportSize: viewport)
        navigation.setZoom(zoom)
        navigation.pan(by: focus.delta, imageExtent: extent, viewportSize: viewport)

        var planner = ResolutionPlanner()
        let plan = planner.plan(
            nativeExtent: native, crop: .neutral, viewportSize: viewport, navigation: navigation)
        let request = RenderRequest(
            source: ImageSource(url: photo, nativeExtent: native),
            document: EditDocument(),
            targetSize: plan.sourceSize,
            sourceROI: completeFrame ? nil : plan.previewSourceROI(nativeExtent: native),
            presentationROI: completeFrame ? nil : plan.renderPresentationROI,
            presentationImageExtent: plan.presentationImageExtent,
            presentationNavigation: navigation,
            quality: .preview,
            output: .raster
        )
        let rendered = await RenderEngine().makeCIImage(request)
        let image = try XCTUnwrap(rendered)

        let surface = PreviewSurface()
        XCTAssertTrue(
            surface.present(
                image, quality: .preview,
                presentationImageExtent: plan.presentationImageExtent,
                coversPresentationExtent: request.coversPresentationExtent,
                layoutImageExtent: request.presentationLayoutExtent,
                presentationNavigation: navigation))
        _ = try await waitForPresentationTexture(surface)

        let coordinator = PreviewSurfaceView.Coordinator()
        let texture = try XCTUnwrap(
            coordinator.renderRetainedTexture(
                surface: surface, navigation: navigation, destinationSize: viewport))
        var bytes = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
        bytes.withUnsafeMutableBytes { raw in
            texture.getBytes(
                raw.baseAddress!, bytesPerRow: texture.width * 4,
                from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
        }
        return Readback(width: texture.width, height: texture.height, bytes: bytes)
    }

    private func isPhoto(_ pixel: (r: Int, g: Int, b: Int, a: Int)) -> Bool {
        pixel.a == 255
            && abs(pixel.r - Self.photoColor.r) <= 6
            && abs(pixel.g - Self.photoColor.g) <= 6
            && abs(pixel.b - Self.photoColor.b) <= 6
    }

    /// Off-photo pixels on the viewport perimeter, described for a failure message.
    private func offPhotoPerimeter(_ readback: Readback) -> [String] {
        var off: [String] = []
        func check(_ x: Int, _ y: Int) {
            let pixel = readback.pixel(x: x, y: y)
            if !isPhoto(pixel) {
                off.append("(\(x),\(y))=\(pixel.r),\(pixel.g),\(pixel.b),\(pixel.a)")
            }
        }
        for x in 0..<readback.width {
            check(x, 0)
            check(x, readback.height - 1)
        }
        for y in 0..<readback.height {
            check(0, y)
            check(readback.width - 1, y)
        }
        return off
    }

    func testROIFrameShowsNoCanvasAtAnyEdgeAcrossZoomPanAndFractionalViewports() async throws {
        let photo = try solidPhoto()
        for viewport in viewports {
            for zoom: CGFloat in [4, 8, 16] {
                for focus in Focus.allCases {
                    let frame = try await readback(
                        photo: photo, zoom: zoom, viewport: viewport, focus: focus,
                        completeFrame: false)
                    let off = offPhotoPerimeter(frame)
                    XCTAssertTrue(
                        off.isEmpty,
                        "ROI frame at \(Int(zoom))x, \(focus), viewport \(viewport) shows canvas "
                            + "on its edge: \(off.prefix(6).joined(separator: " "))")
                }
            }
        }
    }

    /// The mean offset of a frame against an ideal ramp, in native pixels, along each axis. A
    /// ramp whose channels are the native coordinates reads back as that coordinate, so the mean
    /// residual is the frame's registration. It is measured over the interior, where the ramp
    /// does not wrap, and a 256-level wrap is removed before averaging.
    private func rampOffset(
        _ frame: Readback, transform: CanvasTransform
    ) -> (x: Double, y: Double) {
        func wrapped(_ value: Double) -> Double {
            var v = value.truncatingRemainder(dividingBy: 256)
            if v > 128 { v -= 256 }
            if v < -128 { v += 256 }
            return v
        }
        var sumX = 0.0
        var sumY = 0.0
        var count = 0.0
        for y in 10..<(frame.height - 10) {
            for x in 10..<(frame.width - 10) {
                let pixel = frame.pixel(x: x, y: y)
                let nativeX = (CGFloat(x) + 0.5 - transform.origin.x) / transform.scale
                let nativeY = (CGFloat(y) + 0.5 - transform.origin.y) / transform.scale
                sumX += wrapped(Double(pixel.r) - Double(nativeX - 0.5))
                sumY += wrapped(Double(pixel.g) - Double(nativeY - 0.5))
                count += 1
            }
        }
        return (sumX / count, sumY / count)
    }

    /// The ROI frame must land where the complete frame lands. Each frame's own sampling phase is
    /// up to about 0.4 native pixel, so the allowance is set just above that: a larger error is a
    /// shift of the detail that would show as a jump when the frames are swapped.
    /// A larger photo at a modest zoom decodes below native, so the planner's decode grid is not the
    /// native grid. The whole-pixel snap has to hold on that grid too.
    func testROIFrameShowsNoCanvasWhenTheDecodeIsDownsampled() async throws {
        let big = CGSize(width: 2_000, height: 1_200)
        let photo = try writePhoto(named: "roi-solid-large.png", size: big) { _, _ in
            (Self.photoColor.r, Self.photoColor.g, Self.photoColor.b)
        }
        for viewport in viewports {
            for zoom: CGFloat in [2, 3] {
                for focus in Focus.allCases {
                    let frame = try await readback(
                        photo: photo, size: big, zoom: zoom, viewport: viewport, focus: focus,
                        completeFrame: false)
                    let off = offPhotoPerimeter(frame)
                    XCTAssertTrue(
                        off.isEmpty,
                        "downsampled ROI frame at \(zoom)x, \(focus), viewport \(viewport) shows canvas "
                            + "on its edge: \(off.prefix(6).joined(separator: " "))")
                }
            }
        }
    }

    func testROIFrameRegistersWithTheCompleteFrameAtEveryNavigation() async throws {
        let ramp = try writePhoto(named: "roi-ramp.png") { x, y in (x % 256, y % 256, 128) }
        let allowance = 0.6
        for viewport in viewports {
            for zoom: CGFloat in [4, 8, 16] {
                for focus in Focus.allCases {
                    var navigation = CanvasNavigation()
                    let extent = CGRect(origin: .zero, size: native)
                    navigation.updateGeometry(imageExtent: extent, viewportSize: viewport)
                    navigation.setZoom(zoom)
                    navigation.pan(by: focus.delta, imageExtent: extent, viewportSize: viewport)
                    let transform = navigation.transform(imageExtent: extent, viewportSize: viewport)

                    let complete = try await readback(
                        photo: ramp, zoom: zoom, viewport: viewport, focus: focus, completeFrame: true)
                    let roi = try await readback(
                        photo: ramp, zoom: zoom, viewport: viewport, focus: focus, completeFrame: false)
                    let expected = rampOffset(complete, transform: transform)
                    let actual = rampOffset(roi, transform: transform)
                    XCTAssertLessThanOrEqual(
                        abs(actual.x - expected.x), allowance,
                        "ROI frame at \(Int(zoom))x, \(focus), viewport \(viewport) is shifted in x by "
                            + "\(actual.x - expected.x) native px against the complete frame")
                    XCTAssertLessThanOrEqual(
                        abs(actual.y - expected.y), allowance,
                        "ROI frame at \(Int(zoom))x, \(focus), viewport \(viewport) is shifted in y by "
                            + "\(actual.y - expected.y) native px against the complete frame")
                }
            }
        }
    }
}
