import CoreGraphics
import CoreImage
import SwiftUI
import XCTest

@testable import KromoraKit

final class CropModelTests: XCTestCase {
    func testCommonCropAspectRatiosHaveClearCentralizedLabels() {
        XCTAssertEqual(
            CropAspectRatio.allCases.map(\.label),
            ["Original", "Freeform", "1:1", "16:9", "4:5", "5:7", "4:3", "3:5", "3:2", "Custom"])
    }

    func testOrientationLabelsMatchTheNormalizedFrameRatio() throws {
        let imageSize = CGSize(width: 1_000, height: 1_000)
        let expected: [(CropAspectRatio, String, String, CGFloat, CGFloat)] = [
            (.sixteenToNine, "16:9 Landscape", "9:16 Portrait", 16.0 / 9.0, 9.0 / 16.0),
            (.fourToThree, "4:3 Landscape", "3:4 Portrait", 4.0 / 3.0, 3.0 / 4.0),
            (.threeToTwo, "3:2 Landscape", "2:3 Portrait", 3.0 / 2.0, 2.0 / 3.0),
            (.fiveToSeven, "7:5 Landscape", "5:7 Portrait", 7.0 / 5.0, 5.0 / 7.0),
            (.fourToFive, "5:4 Landscape", "4:5 Portrait", 5.0 / 4.0, 4.0 / 5.0),
            (.threeToFive, "5:3 Landscape", "3:5 Portrait", 5.0 / 3.0, 3.0 / 5.0),
        ]

        for (ratio, landscapeLabel, portraitLabel, landscapeValue, portraitValue) in expected {
            XCTAssertEqual(ratio.selectionLabel(for: .landscape), landscapeLabel)
            XCTAssertEqual(ratio.selectionLabel(for: .portrait), portraitLabel)
            XCTAssertEqual(
                landscapeLabel, "\(ratio.shapeLabel(for: .landscape)) Landscape")
            XCTAssertEqual(
                portraitLabel, "\(ratio.shapeLabel(for: .portrait)) Portrait")
            XCTAssertEqual(
                try XCTUnwrap(ratio.normalizedRatio(for: imageSize, orientation: .landscape)),
                landscapeValue, accuracy: 0.000001)
            XCTAssertEqual(
                try XCTUnwrap(ratio.normalizedRatio(for: imageSize, orientation: .portrait)),
                portraitValue, accuracy: 0.000001)
        }
    }

    func testPresetSelectionPreservesCenterAndAdaptsToImageOrientation() throws {
        let sourceRect = CGRect(x: 0.1, y: 0.2, width: 0.6, height: 0.5)
        let landscape = CropOverlayInteraction.applying(
            .threeToTwo, to: sourceRect, imageSize: CGSize(width: 400, height: 200)
        )
        let portrait = CropOverlayInteraction.applying(
            .threeToTwo, to: sourceRect, imageSize: CGSize(width: 200, height: 400)
        )

        XCTAssertEqual(landscape.midX, sourceRect.midX, accuracy: 0.000001)
        XCTAssertEqual(landscape.midY, sourceRect.midY, accuracy: 0.000001)
        XCTAssertEqual(landscape.width * 400 / (landscape.height * 200), 1.5, accuracy: 0.000001)
        XCTAssertEqual(portrait.midX, sourceRect.midX, accuracy: 0.000001)
        XCTAssertEqual(portrait.midY, sourceRect.midY, accuracy: 0.000001)
        XCTAssertEqual(
            portrait.width * 200 / (portrait.height * 400), 2.0 / 3.0, accuracy: 0.000001)
        XCTAssertGreaterThanOrEqual(landscape.minX, 0)
        XCTAssertGreaterThanOrEqual(landscape.minY, 0)
        XCTAssertLessThanOrEqual(landscape.maxX, 1)
        XCTAssertLessThanOrEqual(landscape.maxY, 1)
        XCTAssertGreaterThanOrEqual(portrait.minX, 0)
        XCTAssertGreaterThanOrEqual(portrait.minY, 0)
        XCTAssertLessThanOrEqual(portrait.maxX, 1)
        XCTAssertLessThanOrEqual(portrait.maxY, 1)

        let freeform = CropOverlayInteraction.applying(
            .freeform, to: sourceRect, imageSize: CGSize(width: 400, height: 200)
        )
        XCTAssertEqual(freeform, sourceRect)
    }

    func testPresetResizePreservesPixelRatioAndClampsToBounds() {
        let start = CropOverlayInteraction.applying(
            .sixteenToNine, to: CropAdjustments.unitRect,
            imageSize: CGSize(width: 1600, height: 900)
        )
        let resized = CropOverlayInteraction.resized(
            start,
            handle: .bottomTrailing,
            delta: CGSize(width: 10_000, height: 10_000),
            imageRect: CGRect(x: 0, y: 0, width: 800, height: 450),
            aspectRatio: .sixteenToNine,
            imageSize: CGSize(width: 1600, height: 900)
        )

        XCTAssertEqual(
            resized.width * 1600 / (resized.height * 900), 16.0 / 9.0, accuracy: 0.000001)
        XCTAssertGreaterThanOrEqual(resized.minX, 0)
        XCTAssertGreaterThanOrEqual(resized.minY, 0)
        XCTAssertLessThanOrEqual(resized.maxX, 1)
        XCTAssertLessThanOrEqual(resized.maxY, 1)
    }

    func testTopLeftFixedRatioHorizontalInwardDragMovesLeftEdgeRight() {
        let imageSize = CGSize(width: 1600, height: 900)
        let start = CropOverlayInteraction.applying(
            .threeToTwo,
            orientation: .landscape,
            to: CGRect(x: 0.1, y: 0.1, width: 0.7, height: 0.7),
            imageSize: imageSize
        )
        let resized = CropOverlayInteraction.resized(
            start,
            handle: .topLeading,
            delta: CGSize(width: 80, height: 0),
            imageRect: CGRect(x: 0, y: 0, width: 800, height: 450),
            aspectRatio: .threeToTwo,
            orientation: .landscape,
            imageSize: imageSize
        )

        XCTAssertGreaterThan(resized.minX, start.minX)
        XCTAssertLessThan(resized.width, start.width)
        XCTAssertEqual(
            resized.width * imageSize.width / (resized.height * imageSize.height),
            1.5,
            accuracy: 0.000001
        )
    }

    func testFixedRatioOneAxisResizesSymmetricallyFromEveryCorner() {
        let imageSize = CGSize(width: 1600, height: 900)
        let imageRect = CGRect(x: 0, y: 0, width: 800, height: 450)
        let start = CGRect(x: 0.2, y: 0.2, width: 0.5, height: 0.5)

        for handle in CropHandle.allCases {
            let horizontal = CropOverlayInteraction.resized(
                start,
                handle: handle,
                delta: CGSize(
                    width: handle == .topLeading || handle == .bottomLeading ? 40 : -40, height: 0),
                imageRect: imageRect,
                aspectRatio: .threeToTwo,
                orientation: .landscape,
                imageSize: imageSize
            )
            let vertical = CropOverlayInteraction.resized(
                start,
                handle: handle,
                delta: CGSize(
                    width: 0, height: handle == .topLeading || handle == .topTrailing ? 40 : -40),
                imageRect: imageRect,
                aspectRatio: .threeToTwo,
                orientation: .landscape,
                imageSize: imageSize
            )

            XCTAssertEqual(
                horizontal.width * imageSize.width / (horizontal.height * imageSize.height), 1.5,
                accuracy: 0.000001)
            XCTAssertEqual(
                vertical.width * imageSize.width / (vertical.height * imageSize.height), 1.5,
                accuracy: 0.000001)
            XCTAssertGreaterThan(horizontal.width, 0)
            XCTAssertGreaterThan(vertical.height, 0)
        }
    }

    func testDraggingCropAreaTranslatesInNormalizedBottomLeftSpace() {
        let rect = CGRect(x: 0.2, y: 0.25, width: 0.5, height: 0.4)
        let imageRect = CGRect(x: 10, y: 20, width: 800, height: 400)

        let moved = CropOverlayInteraction.translated(
            rect, delta: CGSize(width: 80, height: -40), imageRect: imageRect
        )

        XCTAssertEqual(moved.origin.x, 0.3, accuracy: 0.000001)
        XCTAssertEqual(moved.origin.y, 0.35, accuracy: 0.000001)
        XCTAssertEqual(moved.width, 0.5, accuracy: 0.000001)
        XCTAssertEqual(moved.height, 0.4, accuracy: 0.000001)
    }

    func testDraggingCropAreaClampsTheWholeFrameToImageBounds() {
        let rect = CGRect(x: 0.2, y: 0.25, width: 0.5, height: 0.4)
        let imageRect = CGRect(x: 0, y: 0, width: 100, height: 100)

        let moved = CropOverlayInteraction.translated(
            rect, delta: CGSize(width: 100, height: 100), imageRect: imageRect
        )

        XCTAssertEqual(moved, rect.offsetBy(dx: 0.3, dy: -0.25))
    }

    func testDraggingCropAreaKeepsNormalizedMovementStableAcrossCanvasScales() {
        let rect = CGRect(x: 0.15, y: 0.2, width: 0.6, height: 0.5)
        let fitImageRect = CGRect(x: 20, y: 10, width: 800, height: 600)
        let zoomedImageRect = CGRect(x: -380, y: -290, width: 1_600, height: 1_200)

        let fitMoved = CropOverlayInteraction.translated(
            rect, delta: CGSize(width: 80, height: -60), imageRect: fitImageRect
        )
        let zoomedMoved = CropOverlayInteraction.translated(
            rect, delta: CGSize(width: 160, height: -120), imageRect: zoomedImageRect
        )

        XCTAssertEqual(fitMoved.origin.x, zoomedMoved.origin.x, accuracy: 0.000001)
        XCTAssertEqual(fitMoved.origin.y, zoomedMoved.origin.y, accuracy: 0.000001)
        XCTAssertEqual(fitMoved.size.width, rect.size.width, accuracy: 0.000001)
        XCTAssertEqual(fitMoved.size.height, rect.size.height, accuracy: 0.000001)
        XCTAssertEqual(zoomedMoved.size.width, rect.size.width, accuracy: 0.000001)
        XCTAssertEqual(zoomedMoved.size.height, rect.size.height, accuracy: 0.000001)
    }

    func testDraggingCropAreaPreservesFixedFrameSize() {
        let rect = CGRect(x: 0.2, y: 0.25, width: 0.5, height: 0.4)
        let moved = CropOverlayInteraction.translated(
            rect, delta: CGSize(width: -30, height: 55),
            imageRect: CGRect(x: 0, y: 0, width: 600, height: 400)
        )

        XCTAssertEqual(moved.size, rect.size)
        XCTAssertGreaterThanOrEqual(moved.minX, 0)
        XCTAssertGreaterThanOrEqual(moved.minY, 0)
        XCTAssertLessThanOrEqual(moved.maxX, 1)
        XCTAssertLessThanOrEqual(moved.maxY, 1)
    }

    func testExplicitPortraitAndLandscapeRatiosIgnoreSourceOrientationAndPersist() throws {
        let imageSize = CGSize(width: 400, height: 800)
        let sourceRect = CGRect(x: 0.3, y: 0.3, width: 0.4, height: 0.4)
        let landscape = CropOverlayInteraction.applying(
            .threeToTwo, orientation: .landscape, to: sourceRect, imageSize: imageSize
        )
        let portrait = CropOverlayInteraction.applying(
            .threeToTwo, orientation: .portrait, to: sourceRect, imageSize: imageSize
        )

        XCTAssertEqual(
            landscape.width * imageSize.width / (landscape.height * imageSize.height), 1.5,
            accuracy: 0.000001)
        XCTAssertEqual(
            portrait.width * imageSize.width / (portrait.height * imageSize.height), 2.0 / 3.0,
            accuracy: 0.000001)
        XCTAssertEqual(landscape.midX, sourceRect.midX, accuracy: 0.000001)
        XCTAssertEqual(portrait.midY, sourceRect.midY, accuracy: 0.000001)

        let crop = CropAdjustments(
            normalizedRect: portrait,
            aspectRatio: .threeToTwo,
            orientation: .portrait
        )
        let restored = try JSONDecoder().decode(
            CropAdjustments.self, from: JSONEncoder().encode(crop)
        )
        XCTAssertEqual(restored, crop)
        XCTAssertEqual(restored.orientation, .portrait)
    }

    func testCropIsNormalizedBoundedAndCodable() throws {
        let crop = CropAdjustments(normalizedRect: CGRect(x: -0.1, y: 0.2, width: 0.8, height: 0.9))
        let rect = try XCTUnwrap(crop.normalizedRect)
        XCTAssertEqual(rect.minX, 0, accuracy: 0.000001)
        XCTAssertEqual(rect.minY, 0.2, accuracy: 0.000001)
        XCTAssertEqual(rect.width, 0.7, accuracy: 0.000001)
        XCTAssertEqual(rect.height, 0.8, accuracy: 0.000001)
        XCTAssertFalse(crop.isIdentity)

        let document = EditDocument(crop: crop)
        let data = try JSONEncoder().encode(document)
        XCTAssertEqual(try JSONDecoder().decode(EditDocument.self, from: data), document)
    }

    func testMissingCropFieldKeepsLegacyDocumentsNeutral() throws {
        let document = try JSONDecoder().decode(
            EditDocument.self, from: Data("{\"version\":1}".utf8))
        XCTAssertEqual(document.crop, .neutral)
        XCTAssertTrue(document.isIdentity)
    }

    func testCropIsCopiedSelectivelyAndComparisonKeepsItsFrame() {
        let crop = CropAdjustments(
            normalizedRect: CGRect(x: 0.1, y: 0.2, width: 0.7, height: 0.6),
            aspectRatio: .fourToThree
        )
        let document = EditDocument(crop: crop, adjustments: [.exposure(ev: 0.5)])
        let clipboard = EditClipboardPayload(document: document)
        XCTAssertEqual(clipboard.crop.normalizedRect, crop.normalizedRect)
        XCTAssertEqual(clipboard.crop.aspectRatio, .fourToThree)

        let result = clipboard.applying(
            to: EditDocument(), destinationIsRAW: false, categories: [.crop]
        )
        XCTAssertEqual(result.crop, crop)
        XCTAssertEqual(document.comparisonBaseline.crop, crop)
        XCTAssertTrue(document.hasVisibleLookEdits)
    }

    func testPresetSelectionIsPersistedAsPartOfTheCropEdit() throws {
        let crop = CropAdjustments(
            normalizedRect: CGRect(x: 0, y: 0.125, width: 1, height: 0.75),
            aspectRatio: .sixteenToNine
        )
        let document = EditDocument(crop: crop)
        let restored = try JSONDecoder().decode(
            EditDocument.self, from: JSONEncoder().encode(document)
        )
        XCTAssertEqual(restored.crop, crop)
        XCTAssertFalse(restored.isIdentity)
    }

    func testCropClampingRejectsDegenerateInput() {
        XCTAssertEqual(
            CropAdjustments(normalizedRect: CGRect(x: 0, y: 0, width: 0, height: 1)), .neutral)
        XCTAssertEqual(CropAdjustments(normalizedRect: nil), .neutral)
    }

    func testGeometryDefaultsAndCodableMigrationAreNeutral() throws {
        let legacy = try JSONDecoder().decode(
            CropAdjustments.self,
            from: Data("{\"normalizedRect\":null,\"aspectRatio\":\"Freeform\"}".utf8)
        )
        XCTAssertEqual(legacy, .neutral)

        let crop = CropAdjustments(
            normalizedRect: CGRect(x: 0.1, y: 0.2, width: 0.7, height: 0.6),
            aspectRatio: .fourToFive,
            orientation: .portrait,
            straightenAngle: 18.5,
            flipHorizontal: true,
            flipVertical: true
        )
        XCTAssertEqual(
            try JSONDecoder().decode(CropAdjustments.self, from: JSONEncoder().encode(crop)), crop)
        XCTAssertEqual(CropAdjustments(straightenAngle: 100).straightenAngle, 45)
        XCTAssertEqual(CropAdjustments(straightenAngle: -100).straightenAngle, -45)
    }

    func testPerspectiveDefaultsAreBoundedAndCodable() throws {
        XCTAssertEqual(CropAdjustments().verticalPerspective, 0)
        XCTAssertEqual(CropAdjustments().horizontalPerspective, 0)
        XCTAssertEqual(
            CropAdjustments(verticalPerspective: 2, horizontalPerspective: -2),
            CropAdjustments(
                verticalPerspective: CropAdjustments.maximumPerspective,
                horizontalPerspective: -CropAdjustments.maximumPerspective
            )
        )

        let crop = CropAdjustments(
            normalizedRect: CGRect(x: 0.1, y: 0.2, width: 0.7, height: 0.6),
            verticalPerspective: 0.35,
            horizontalPerspective: -0.2
        )
        XCTAssertEqual(
            try JSONDecoder().decode(CropAdjustments.self, from: JSONEncoder().encode(crop)), crop)
        XCTAssertFalse(crop.isIdentity)
        XCTAssertTrue(crop.hasGeometryTransform)
    }

    func testOriginalAspectIsSourcePixelIdentityWithoutResettingCrop() {
        let crop = CGRect(x: 0.1, y: 0.15, width: 0.6, height: 0.5)
        let original = CropOverlayInteraction.applying(
            .original, to: crop, imageSize: CGSize(width: 400, height: 200))
        XCTAssertEqual(original.midX, crop.midX, accuracy: 0.000001)
        XCTAssertEqual(original.midY, crop.midY, accuracy: 0.000001)
        XCTAssertEqual(
            original.width * 400 / (original.height * 200), 2, accuracy: 0.000001)
    }

    func testStraightenFrameIsContainedAndKeepsItsPixelRatioAcrossTheAllowedAngles() {
        let sourceSize = CGSize(width: 1_600, height: 900)
        let targets: [(String, CGFloat)] = [
            ("square", 1), ("three-two", 1.5), ("two-three", 2.0 / 3.0),
            ("sixteen-nine", 16.0 / 9.0), ("four-five", 4.0 / 5.0),
            ("original", sourceSize.width / sourceSize.height), ("freeform", 1.2),
        ]

        for angle in stride(from: -45.0, through: 45.0, by: 1.0) {
            let bounding = CropOverlayInteraction.rotatedImageExtent(
                of: sourceSize, angle: angle)
            for (label, pixelRatio) in targets {
                let frame = CropOverlayInteraction.largestInscribedRect(
                    sourceSize: sourceSize, angle: angle, pixelAspectRatio: pixelRatio)
                XCTAssertTrue(
                    CropOverlayInteraction.isContained(
                        frame, inRotatedImageOf: sourceSize, angle: angle),
                    "\(label) escaped at \(angle)°: \(frame)")
                XCTAssertEqual(
                    frame.width * bounding.width / (frame.height * bounding.height), pixelRatio,
                    accuracy: 0.000001,
                    "\(label) changed ratio at \(angle)°")
            }
        }
    }

    func testStraightenMoveAndResizeStayInsideTheRotatedImageAndKeepRatio() {
        let sourceSize = CGSize(width: 1_600, height: 900)
        let angle = 32.0
        let bounding = CropOverlayInteraction.rotatedImageExtent(of: sourceSize, angle: angle)
        let imageRect = CGRect(origin: .zero, size: bounding)
        let start = CropOverlayInteraction.largestInscribedRect(
            sourceSize: sourceSize, angle: angle, pixelAspectRatio: 1.5)
        let moved = CropOverlayInteraction.translated(
            start, delta: CGSize(width: 50_000, height: -50_000), imageRect: imageRect,
            rotatedSourceSize: sourceSize, straightenAngle: angle, pixelAspectRatio: 1.5)
        let resized = CropOverlayInteraction.resized(
            start, handle: .bottomTrailing, delta: CGSize(width: 50_000, height: 50_000),
            imageRect: imageRect, aspectRatio: .threeToTwo, orientation: .landscape,
            imageSize: bounding, straightenAngle: angle, sourceImageSize: sourceSize,
            pixelAspectRatio: 1.5)

        for frame in [moved, resized] {
            XCTAssertTrue(
                CropOverlayInteraction.isContained(
                    frame, inRotatedImageOf: sourceSize, angle: angle))
            XCTAssertEqual(
                frame.width * bounding.width / (frame.height * bounding.height), 1.5,
                accuracy: 0.000001)
        }
    }

    func testStraightenReversalOnlyKeepsOrShrinksTheFrame() {
        let sourceSize = CGSize(width: 1_600, height: 900)
        let initial = CropOverlayInteraction.largestInscribedRect(
            sourceSize: sourceSize, angle: 0, pixelAspectRatio: 1.5)
        let tilted = CropOverlayInteraction.reframedForStraightenChange(
            initial, sourceSize: sourceSize, oldAngle: 0, newAngle: 32, pixelAspectRatio: 1.5)
        let restored = CropOverlayInteraction.reframedForStraightenChange(
            tilted, sourceSize: sourceSize, oldAngle: 32, newAngle: 0, pixelAspectRatio: 1.5)
        let initialArea = initial.width * sourceSize.width * initial.height * sourceSize.height
        let restoredArea = restored.width * sourceSize.width * restored.height * sourceSize.height

        XCTAssertLessThanOrEqual(restoredArea, initialArea + 0.000001)
        XCTAssertTrue(
            CropOverlayInteraction.isContained(
                restored, inRotatedImageOf: sourceSize, angle: 0))
        XCTAssertEqual(
            restored.width * sourceSize.width / (restored.height * sourceSize.height), 1.5,
            accuracy: 0.000001)
    }
}

final class CropPipelineTests: TempDirectoryTestCase {
    private var source: ImageSource!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let url = try Fixtures.writeGradientPNG(
            width: 96, height: 64, named: "crop.png", in: tempDirectory)
        source = ImageSource(url: url, nativeExtent: CGSize(width: 96, height: 64))
    }

    func testNormalizedCropChangesExtentWithoutRasterizingTheGraph() throws {
        let input = CIImage(color: CIColor(red: 1, green: 0, blue: 0)).cropped(
            to: CGRect(x: 10, y: 20, width: 80, height: 40)
        )
        let result = RenderPipeline.applyCrop(
            CropAdjustments(normalizedRect: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)),
            to: input
        )
        XCTAssertEqual(result.extent, CGRect(x: 30, y: 30, width: 40, height: 20))
    }

    func testPreviewAndFullResolutionExportUseTheSameCropExtentAndPixels() async throws {
        let engine = RenderEngine()
        let document = EditDocument(
            effects: EffectsAdjustments(vignette: VignetteAdjustments(amount: 45)),
            crop: CropAdjustments(
                normalizedRect: CGRect(x: 0.25, y: 0.125, width: 0.5, height: 0.75),
                aspectRatio: .square
            )
        )
        let rendered = await engine.makeCGImage(
            source: source, document: document, lut: nil, scale: .full, space: .current
        )
        let preview: CGImage = try XCTUnwrap(rendered)
        let exported = try await engine.encode(
            source: source, document: document, lut: nil, scale: .full,
            format: .png, quality: 1, space: .current
        )
        let decoded = try Pixels.decode(exported)

        XCTAssertEqual(preview.width, 48)
        XCTAssertEqual(preview.height, 48)
        XCTAssertEqual(decoded.width, preview.width)
        XCTAssertEqual(decoded.height, preview.height)
        assertPixelsEqual(
            try Pixels.bytes(of: preview), try Pixels.bytes(of: decoded),
            "preview and export must retain crop and post-crop effects identically")
    }

    func testPresetCropPreviewAndFullResolutionExportHaveTheSameExtent() async throws {
        let cropRect = CropOverlayInteraction.applying(
            .sixteenToNine, to: CropAdjustments.unitRect, imageSize: CGSize(width: 96, height: 64)
        )
        let document = EditDocument(
            crop: CropAdjustments(
                normalizedRect: cropRect, aspectRatio: .sixteenToNine
            ))
        let engine = RenderEngine()
        let rendered = await engine.makeCGImage(
            source: source, document: document, lut: nil, scale: .full, space: .current
        )
        let preview = try XCTUnwrap(rendered)
        let exported = try await engine.encode(
            source: source, document: document, lut: nil, scale: .full,
            format: .png, quality: 1, space: .current
        )
        let decoded = try Pixels.decode(exported)

        XCTAssertEqual(preview.width, 96)
        XCTAssertEqual(preview.height, 54)
        XCTAssertEqual(decoded.width, preview.width)
        XCTAssertEqual(decoded.height, preview.height)
        assertPixelsEqual(
            try Pixels.bytes(of: preview), try Pixels.bytes(of: decoded),
            "preset preview and export must retain the same crop extent")
    }

    func testStraightenCropPreviewAndExportHaveOpaqueCornerPixels() async throws {
        let engine = RenderEngine()
        let sourceSize = source.nativeExtent
        for angle in [-45.0, -30.0, 15.0, 45.0] {
            let frame = CropOverlayInteraction.largestInscribedRect(
                sourceSize: sourceSize, angle: angle, pixelAspectRatio: 1.5)
            let document = EditDocument(
                crop: CropAdjustments(
                    normalizedRect: frame, aspectRatio: .threeToTwo,
                    orientation: .landscape, straightenAngle: angle
                ))
            let renderedPreview = await engine.makeCGImage(
                source: source, document: document, lut: nil, scale: .full, space: .current
            )
            let preview = try XCTUnwrap(renderedPreview)
            let exported = try await engine.encode(
                source: source, document: document, lut: nil, scale: .full,
                format: .png, quality: 1, space: .current
            )
            let decoded = try Pixels.decode(exported)
            let images: [(String, [UInt8], Int, Int)] = [
                ("preview", try Pixels.bytes(of: preview), preview.width, preview.height),
                ("export", try Pixels.bytes(of: decoded), decoded.width, decoded.height),
            ]
            for (name, pixels, width, height) in images {
                let corners = [
                    3,
                    (width - 1) * 4 + 3,
                    (height - 1) * width * 4 + 3,
                    ((height - 1) * width + width - 1) * 4 + 3,
                ]
                for index in corners {
                    XCTAssertGreaterThan(
                        pixels[index], 0,
                        "\(name) has a transparent corner at \(angle)°")
                }
            }
        }
    }

    func testFlipAndStraightenComposeBeforeCrop() async throws {
        let engine = RenderEngine()
        let document = EditDocument(
            crop: CropAdjustments(
                normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8),
                straightenAngle: 12,
                flipHorizontal: true
            ))
        let rendered = await engine.makeCGImage(
            source: source, document: document, lut: nil, scale: .full, space: .current)
        let image = try XCTUnwrap(rendered)
        XCTAssertGreaterThan(image.width, 0)
        XCTAssertGreaterThan(image.height, 0)
        XCTAssertNotEqual(image.width, 96, "straighten should change the pre-crop geometry")
    }

    func testPerspectivePreviewAndExportHaveTheSameComposition() async throws {
        let engine = RenderEngine()
        let identity = await engine.makeCGImage(
            source: source, document: EditDocument(), lut: nil, scale: .full, space: .current
        )
        let perspectiveOnly = EditDocument(
            crop: CropAdjustments(
                verticalPerspective: 0.35, horizontalPerspective: -0.25
            ))
        let perspectiveOnlyRendered = await engine.makeCGImage(
            source: source, document: perspectiveOnly, lut: nil, scale: .full, space: .current
        )
        let perspectiveOnlyImage = try XCTUnwrap(perspectiveOnlyRendered)
        XCTAssertEqual(perspectiveOnlyImage.width, try XCTUnwrap(identity).width)
        XCTAssertEqual(perspectiveOnlyImage.height, try XCTUnwrap(identity).height)
        XCTAssertNotEqual(
            try XCTUnwrap(identity).dataProvider?.data,
            perspectiveOnlyImage.dataProvider?.data,
            "perspective must change preview pixels"
        )
        let document = EditDocument(
            crop: CropAdjustments(
                normalizedRect: CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.8),
                straightenAngle: 7,
                flipHorizontal: true,
                verticalPerspective: 0.35,
                horizontalPerspective: -0.25
            ))
        let renderedImage = await engine.makeCGImage(
            source: source, document: document, lut: nil, scale: .full, space: .current
        )
        let rendered = try XCTUnwrap(renderedImage)
        let exported = try await engine.encode(
            source: source, document: document, lut: nil, scale: .full,
            format: .png, quality: 1, space: .current
        )
        let decoded = try Pixels.decode(exported)
        XCTAssertGreaterThan(rendered.width, 0)
        XCTAssertGreaterThan(rendered.height, 0)
        XCTAssertEqual(decoded.width, rendered.width)
        XCTAssertEqual(decoded.height, rendered.height)
        assertPixelsEqual(
            try Pixels.bytes(of: rendered), try Pixels.bytes(of: decoded),
            "perspective preview and export must share the geometry pipeline")
    }
}

extension CropPipelineTests {
    /// KRMA-1081: crop mode requests an interactive, unrotated frame with no ROI. Every axis and
    /// sign must change the pixels while the output dimensions stay equal to the identity frame.
    func testInteractiveCropModePerspectiveChangesPixelsOnBothAxes() async throws {
        let engine = RenderEngine()
        func frame(_ crop: CropAdjustments) async throws -> CGImage {
            let request = RenderRequest(
                source: source, document: EditDocument(crop: crop),
                targetSize: CGSize(width: 96, height: 64),
                quality: .interactive, output: .raster
            )
            let image = await engine.makeCGImage(request)
            return try XCTUnwrap(image)
        }
        let identity = try await frame(CropAdjustments())
        let identityBytes = try Pixels.bytes(of: identity)
        for (name, crop) in [
            ("vertical +", CropAdjustments(verticalPerspective: 0.3)),
            ("vertical -", CropAdjustments(verticalPerspective: -0.3)),
            ("horizontal +", CropAdjustments(horizontalPerspective: 0.3)),
            ("horizontal -", CropAdjustments(horizontalPerspective: -0.3)),
        ] {
            let image = try await frame(crop)
            XCTAssertEqual(image.width, identity.width, name)
            XCTAssertEqual(image.height, identity.height, name)
            XCTAssertNotEqual(
                try Pixels.bytes(of: image), identityBytes,
                "\(name) interactive perspective must change the frame")
        }
    }
}

#if os(macOS)
    @MainActor
    final class CropWorkflowTests: TempDirectoryTestCase {
        private enum WaitError: Error {
            case timedOut
        }

        private func waitUntil(_ description: String, _ condition: @MainActor () -> Bool)
            async throws
        {
            let deadline = Date().addingTimeInterval(5)
            while !condition() {
                if Date() > deadline { return XCTFail("timed out waiting for \(description)") }
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        /// Wait for the request that represents a state transition, rather than merely waiting for the
        /// log to grow. A cancelled or superseded preview may still reach the fake engine after the
        /// caller has submitted a newer request, so a count increase alone does not identify which
        /// transition was captured.
        private func waitForPreviewRequest(
            after count: Int = 0,
            matching description: String,
            on engine: FakeRenderEngine,
            predicate: @MainActor (FakeRenderEngine.Request) -> Bool
        ) async throws -> FakeRenderEngine.Request {
            let deadline = Date().addingTimeInterval(5)
            while true {
                let requests = await engine.previewRequests
                if let request = requests.dropFirst(count).first(where: predicate) {
                    return request
                }
                if Date() > deadline {
                    XCTFail("timed out waiting for \(description)")
                    throw WaitError.timedOut
                }
                try await Task.sleep(for: .milliseconds(10))
            }
        }

        func testDraftIsTransientCancelIsFreeAndCommitIsUndoable() async throws {
            let url = try Fixtures.writeGradientPNG(
                width: 32, height: 24, named: "workflow.png", in: tempDirectory)
            let viewModel = makeAppViewModel(
                engine: FakeRenderEngine(),
                editStore: makeInMemoryEditStore()
            )
            viewModel.openImage(url: url)
            try await waitUntil("the source image") { viewModel.sourceImage != nil }

            viewModel.beginCrop()
            viewModel.updateCropDraft(CGRect(x: 0.1, y: 0.2, width: 0.7, height: 0.6))
            XCTAssertTrue(viewModel.isCropToolActive)
            XCTAssertTrue(
                viewModel.document.crop.isIdentity, "a draft must not change the document")
            viewModel.cancelCrop()
            XCTAssertFalse(viewModel.isCropToolActive)
            XCTAssertTrue(viewModel.document.crop.isIdentity)
            XCTAssertEqual(viewModel.undoDepth, 0)

            viewModel.beginCrop()
            viewModel.updateCropDraft(CGRect(x: 0.1, y: 0.2, width: 0.7, height: 0.6))
            viewModel.commitCrop()
            let committed = CropAdjustments(
                normalizedRect: CGRect(x: 0.1, y: 0.2, width: 0.7, height: 0.6))
            XCTAssertEqual(viewModel.document.crop, committed)
            XCTAssertEqual(viewModel.undoDepth, 1)

            viewModel.undo()
            XCTAssertTrue(viewModel.document.crop.isIdentity)
            viewModel.redo()
            XCTAssertEqual(viewModel.document.crop, committed)
        }

        func testStraightenAdjustsTheTransientDraftAndCommitKeepsTheSafeFrame() async throws {
            let url = try Fixtures.writeGradientPNG(
                width: 32, height: 24, named: "straighten-workflow.png", in: tempDirectory)
            let viewModel = makeAppViewModel(
                engine: FakeRenderEngine(), editStore: makeInMemoryEditStore())
            viewModel.openImage(url: url)
            try await waitUntil("the source image") { viewModel.sourceImage != nil }

            viewModel.beginCrop()
            viewModel.selectCropAspectRatio(.threeToTwo, orientation: .landscape)
            viewModel.setCropStraightenAngle(30)
            let frame = try XCTUnwrap(viewModel.cropDraft)
            XCTAssertTrue(
                CropOverlayInteraction.isContained(
                    frame, inRotatedImageOf: viewModel.sourceSize, angle: 30))
            let rotatedSize = CropOverlayInteraction.rotatedImageExtent(
                of: viewModel.sourceSize, angle: 30)
            XCTAssertEqual(
                frame.width * rotatedSize.width / (frame.height * rotatedSize.height), 1.5,
                accuracy: 0.000001)

            viewModel.commitCrop()
            XCTAssertTrue(
                CropOverlayInteraction.isContained(
                    try XCTUnwrap(viewModel.document.crop.normalizedRect),
                    inRotatedImageOf: viewModel.sourceSize, angle: 30))
            XCTAssertEqual(viewModel.document.crop.straightenAngle, 30, accuracy: 0.000001)
        }

        func testCommittedStraightenPreviewRequestUsesGeometryPresentationExtent() async throws {
            let fake = FakeRenderEngine()
            let url = try Fixtures.writeGradientPNG(
                width: 32, height: 24, named: "straighten-presentation.png", in: tempDirectory)
            let viewModel = makeAppViewModel(
                engine: fake, editStore: makeInMemoryEditStore())
            viewModel.openImage(url: url)
            try await waitUntil("the source image") { viewModel.sourceImage != nil }

            viewModel.beginCrop()
            viewModel.setCropStraightenAngle(30)
            viewModel.commitCrop()

            let request = try await waitForPreviewRequest(
                matching: "the committed straightened preview", on: fake
            ) { request in
                request.document.crop.straightenAngle == 30
            }
            let source = try XCTUnwrap(request.source)
            let native = request.document.rotation.orientedExtent(source.nativeExtent)
            let factor = request.scale.factor(for: native)
            let scaledNative = CGSize(width: native.width * factor, height: native.height * factor)
            let geometry = RenderPipeline.geometryExtent(
                of: scaledNative, for: request.document.crop)
            let crop = try XCTUnwrap(request.document.crop.normalizedRect)
            let expected = CGSize(
                width: crop.width * geometry.width,
                height: crop.height * geometry.height
            )
            let presentation = try XCTUnwrap(request.presentationImageExtent)

            XCTAssertNil(
                request.sourceROI, "straightened previews must use a complete-frame request")
            XCTAssertEqual(presentation.width, expected.width, accuracy: 0.001)
            XCTAssertEqual(presentation.height, expected.height, accuracy: 0.001)
            XCTAssertEqual(
                presentation.width / presentation.height,
                expected.width / expected.height,
                accuracy: 0.000001
            )
        }

        func testCropGeometrySliderChangesKeepOneDisplayGenerationPerDragAndSettleAfterRelease()
            async throws
        {
            let fake = FakeRenderEngine()
            let url = try Fixtures.writeGradientPNG(
                width: 32, height: 24, named: "interactive-geometry.png", in: tempDirectory)
            let viewModel = makeAppViewModel(
                engine: fake, editStore: makeInMemoryEditStore())
            viewModel.openImage(url: url)
            try await waitUntil("the source image") { viewModel.sourceImage != nil }

            viewModel.beginCrop()
            viewModel.beginPreviewInteraction()
            let previousRevision = viewModel.displayRevision

            let changes: [(@MainActor () -> Void, (FakeRenderEngine.Request) -> Bool)] = [
                (
                    { viewModel.setCropStraightenAngle(12) },
                    { request in
                        request.document.crop.straightenAngle == 0
                    }
                ),
                (
                    { viewModel.setCropStraightenAngle(24) },
                    { request in
                        request.document.crop.straightenAngle == 0
                    }
                ),
                (
                    { viewModel.setCropVerticalPerspective(0.2) },
                    { request in
                        request.document.crop.verticalPerspective == 0.2
                    }
                ),
                (
                    { viewModel.setCropHorizontalPerspective(-0.15) },
                    { request in
                        request.document.crop.horizontalPerspective == -0.15
                    }
                ),
            ]

            for (change, matches) in changes {
                let before = await fake.previewRequests.count
                let beforeSurfaceRevision = viewModel.previewSurface.revision
                change()
                _ = try await waitForPreviewRequest(
                    after: before, matching: "interactive crop geometry request", on: fake
                ) { request in
                    guard case .interactive = request.scale else { return false }
                    return matches(request)
                }
                XCTAssertEqual(
                    viewModel.displayRevision, previousRevision,
                    "values inside one drag share the fence so slower in-flight frames can still present"
                )
                try await waitUntil("the published interactive crop geometry frame") {
                    viewModel.previewSurface.revision > beforeSurfaceRevision
                }
            }

            viewModel.endPreviewInteraction()
            _ = try await waitForPreviewRequest(
                matching: "settled crop geometry request", on: fake
            ) { request in
                guard case .preview = request.scale else { return false }
                return request.document.crop.straightenAngle == 0
                    && request.document.crop.verticalPerspective == 0.2
                    && request.document.crop.horizontalPerspective == -0.15
            }
        }

        /// KRMA-1081: real engine, real view model. Each live perspective value must reach the
        /// presented surface as a new frame whose pixels differ from the previous one.
        func testLivePerspectiveReachesThePresentedSurfaceOnBothAxes() async throws {
            let size = 160
            let context = try XCTUnwrap(
                CGContext(
                    data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: size, height: size))
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            for step in stride(from: 8, to: size, by: 24) {
                context.fill(CGRect(x: step, y: 0, width: 6, height: size))
                context.fill(CGRect(x: 0, y: step, width: size, height: 6))
            }
            let url = try Fixtures.writePNG(
                try XCTUnwrap(context.makeImage()), named: "grid.png", in: tempDirectory)
            let viewModel = makeAppViewModel(
                engine: RenderEngine(), editStore: makeInMemoryEditStore())
            viewModel.openImage(url: url)
            try await waitUntil("the source image") { viewModel.sourceImage != nil }
            try await waitUntil("the first presented frame") {
                viewModel.previewSurface.image != nil
            }

            viewModel.beginCrop()
            viewModel.beginPreviewInteraction()
            let ciContext = CIContext()
            func presentedBytes() throws -> [UInt8] {
                let image = try XCTUnwrap(viewModel.previewSurface.image)
                let rendered = try XCTUnwrap(ciContext.createCGImage(image, from: image.extent))
                return try Pixels.bytes(of: rendered)
            }
            var previous = try presentedBytes()
            let changes: [(String, @MainActor () -> Void)] = [
                ("vertical +", { viewModel.setCropVerticalPerspective(0.3) }),
                ("vertical -", { viewModel.setCropVerticalPerspective(-0.3) }),
                ("horizontal +", { viewModel.setCropHorizontalPerspective(0.3) }),
                ("horizontal -", { viewModel.setCropHorizontalPerspective(-0.3) }),
            ]
            for (name, change) in changes {
                let before = viewModel.previewSurface.revision
                change()
                try await waitUntil("\(name) presented frame") {
                    viewModel.previewSurface.revision > before
                }
                let current = try presentedBytes()
                XCTAssertNotEqual(
                    current, previous, "\(name) must visibly change the presented frame")
                previous = current
            }
            viewModel.endPreviewInteraction()
        }

        /// The drawn texture, not just the published image, must change with each live perspective value.
        func testLivePerspectiveChangesTheDrawnTextureOnBothAxes() async throws {
            let size = 160
            let context = try XCTUnwrap(
                CGContext(
                    data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: size, height: size))
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            for step in stride(from: 8, to: size, by: 24) {
                context.fill(CGRect(x: step, y: 0, width: 6, height: size))
                context.fill(CGRect(x: 0, y: step, width: size, height: 6))
            }
            let url = try Fixtures.writePNG(
                try XCTUnwrap(context.makeImage()), named: "grid-drawn.png", in: tempDirectory)
            let viewModel = makeAppViewModel(
                engine: RenderEngine(), editStore: makeInMemoryEditStore())
            viewModel.openImage(url: url)
            try await waitUntil("the source image") { viewModel.sourceImage != nil }
            try await waitUntil("the first presented frame") {
                viewModel.previewSurface.image != nil
            }

            viewModel.beginCrop()
            viewModel.beginPreviewInteraction()
            let coordinator = PreviewSurfaceView.Coordinator()
            func drawnBytes() async throws -> [UInt8] {
                let surface = viewModel.previewSurface
                try await waitUntil("a materialized texture") { surface.presentationTexture != nil }
                let texture = try XCTUnwrap(
                    coordinator.renderRetainedTexture(
                        surface: surface, navigation: viewModel.canvasState.navigation,
                        destinationSize: CGSize(width: 160, height: 160)))
                var bytes = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
                bytes.withUnsafeMutableBytes { raw in
                    texture.getBytes(
                        raw.baseAddress!, bytesPerRow: texture.width * 4,
                        from: MTLRegionMake2D(0, 0, texture.width, texture.height), mipmapLevel: 0)
                }
                return bytes
            }
            var previous = try await drawnBytes()
            let changes: [(String, @MainActor () -> Void)] = [
                ("vertical +", { viewModel.setCropVerticalPerspective(0.3) }),
                ("vertical -", { viewModel.setCropVerticalPerspective(-0.3) }),
                ("horizontal +", { viewModel.setCropHorizontalPerspective(0.3) }),
                ("horizontal -", { viewModel.setCropHorizontalPerspective(-0.3) }),
            ]
            for (name, change) in changes {
                let before = viewModel.previewSurface.revision
                change()
                try await waitUntil("\(name) presented frame") {
                    viewModel.previewSurface.revision > before
                        && viewModel.previewSurface.presentationTexture != nil
                }
                let current = try await drawnBytes()
                XCTAssertNotEqual(current, previous, "\(name) must change the drawn texture")
                previous = current
            }
            viewModel.endPreviewInteraction()
        }

        /// The drawn texture, not just the published image, must change with each live perspective value.
        /// A tone curve adds prefix work, which the engine caches for reduced-scale renders. The
        /// cache key must include the crop geometry, or perspective set after the prefix was cached
        /// keeps returning the unwarped image.
        func testLivePerspectiveStillAppliesAfterAToneCurveEdit() async throws {
            let size = 600
            let context = try XCTUnwrap(
                CGContext(
                    data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ))
            context.setFillColor(CGColor(gray: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: size, height: size))
            context.setFillColor(CGColor(gray: 0.2, alpha: 1))
            for step in stride(from: 20, to: size, by: 60) {
                context.fill(CGRect(x: step, y: 0, width: 6, height: size))
                context.fill(CGRect(x: 0, y: step, width: size, height: 6))
            }
            let url = try Fixtures.writePNG(
                try XCTUnwrap(context.makeImage()), named: "curve-grid.png", in: tempDirectory)
            let viewModel = makeAppViewModel(
                engine: RenderEngine(), editStore: makeInMemoryEditStore())
            viewModel.openImage(url: url)
            try await waitUntil("the source image") { viewModel.sourceImage != nil }
            try await waitUntil("the first presented frame") {
                viewModel.previewSurface.image != nil
            }
            viewModel.addToneCurvePoint(input: 0.5, output: 0.35)
            try await waitUntil("the curve edit") { !viewModel.document.light.toneCurve.isIdentity }

            viewModel.beginCrop()
            viewModel.beginPreviewInteraction()
            let ciContext = CIContext()
            func presentedBytes() throws -> [UInt8] {
                let image = try XCTUnwrap(viewModel.previewSurface.image)
                return try Pixels.bytes(
                    of: try XCTUnwrap(ciContext.createCGImage(image, from: image.extent)))
            }
            try await Task.sleep(for: .seconds(1))
            viewModel.setCropHorizontalPerspective(0)
            try await Task.sleep(for: .milliseconds(800))
            let neutral = try presentedBytes()
            let before = viewModel.previewSurface.revision
            viewModel.setCropHorizontalPerspective(0.65)
            try await waitUntil("the perspective frame") {
                viewModel.previewSurface.revision > before
            }
            try await Task.sleep(for: .milliseconds(800))
            XCTAssertNotEqual(
                try presentedBytes(), neutral,
                "perspective must change the frame with a tone curve applied")
            viewModel.endPreviewInteraction()
        }

        func testCropStraightenUsesViewSpaceRotationWhileThePreviewRequestStaysUnstraightened()
            async throws
        {
            let fake = FakeRenderEngine()
            let url = try Fixtures.writeGradientPNG(
                width: 32, height: 24, named: "view-space-straighten.png", in: tempDirectory)
            let viewModel = makeAppViewModel(engine: fake, editStore: makeInMemoryEditStore())
            viewModel.openImage(url: url)
            try await waitUntil("the source image") { viewModel.sourceImage != nil }

            viewModel.beginCrop()
            viewModel.beginPreviewInteraction()
            viewModel.setCropStraightenAngle(24)
            _ = try await waitForPreviewRequest(
                matching: "view-space straighten request", on: fake
            ) { request in
                guard case .interactive = request.scale else { return false }
                return request.document.crop.straightenAngle == 0
            }

            XCTAssertEqual(viewModel.cropStraightenAngle, 24, accuracy: 0.000001)
            viewModel.endPreviewInteraction()
        }

        func testCropModeOwnsAndRestoresEditChromeState() {
            let viewModel = makeAppViewModel(engine: FakeRenderEngine())
            viewModel.sourceImage = CIImage(color: .gray).cropped(
                to: CGRect(x: 0, y: 0, width: 100, height: 80)
            )
            viewModel.inspectorState.isPresented = false
            viewModel.inspectorState.tab = .effects
            viewModel.isSourceBrowserPresented = true

            viewModel.beginCrop()

            XCTAssertTrue(viewModel.isCropToolActive)
            XCTAssertTrue(viewModel.inspectorState.isPresented)
            XCTAssertTrue(viewModel.availableInspectorTabs.isEmpty)
            XCTAssertFalse(viewModel.isSourceBrowserPresented)

            viewModel.cancelCrop()

            XCTAssertFalse(viewModel.isCropToolActive)
            XCTAssertFalse(viewModel.inspectorState.isPresented)
            XCTAssertEqual(viewModel.inspectorState.tab, .effects)
            XCTAssertTrue(viewModel.isSourceBrowserPresented)
        }

        func testCropToolOpenUnchangedTestRequestsTheFullUncroppedSource() async throws {
            let fake = FakeRenderEngine()
            let viewModel = makeAppViewModel(
                engine: fake,
                editStore: makeInMemoryEditStore()
            )
            let url = try Fixtures.writeGradientPNG(
                width: 32, height: 24, named: "roi-tool.png", in: tempDirectory)
            viewModel.openImage(url: url)
            try await waitUntil("the source image") { viewModel.sourceImage != nil }
            while (await fake.previewRequests).isEmpty {
                try await Task.sleep(for: .milliseconds(10))
            }

            viewModel.beginCrop()
            viewModel.updateCropDraft(CGRect(x: 0.2, y: 0.2, width: 0.6, height: 0.6))
            viewModel.commitCrop()
            while !(await fake.previewRequests).contains(where: { !$0.document.crop.isIdentity }) {
                try await Task.sleep(for: .milliseconds(10))
            }

            let before = await fake.previewRequests.count
            viewModel.beginCrop()
            let entryRequest = try await waitForPreviewRequest(
                after: before, matching: "the uncropped interactive crop-entry preview", on: fake
            ) {
                guard case .interactive = $0.scale else { return false }
                return $0.document.crop.isIdentity && $0.sourceROI == nil
            }
            XCTAssertEqual(entryRequest.document.crop, .neutral)

            let settledRequest = try await waitForPreviewRequest(
                after: before, matching: "the settled uncropped crop-entry preview", on: fake
            ) {
                guard case .preview(let size) = $0.scale else { return false }
                return $0.document.crop.isIdentity && $0.sourceROI == nil
                    && size == CGSize(width: 32, height: 24)
            }
            XCTAssertEqual(settledRequest.document.crop, .neutral)
        }

        func testCropChromeActivatesWithoutWaitingForTheEntryRender() {
            let viewModel = makeAppViewModel(engine: FakeRenderEngine())
            viewModel.sourceImage = CIImage(color: .gray).cropped(
                to: CGRect(x: 0, y: 0, width: 6_000, height: 4_000)
            )
            viewModel.inspectorState.isPresented = false
            viewModel.isSourceBrowserPresented = true

            let started = ContinuousClock.now
            viewModel.beginCrop()
            let elapsed = started.duration(to: .now)

            XCTAssertTrue(viewModel.isCropToolActive)
            XCTAssertTrue(viewModel.inspectorState.isPresented)
            XCTAssertFalse(viewModel.isSourceBrowserPresented)
            XCTAssertLessThan(elapsed, .milliseconds(100))
        }

        func testSelectingPresetStaysDraftUntilApplyAndUndoRedoRestoresTheRatio() async throws {
            let url = try Fixtures.writeGradientPNG(
                width: 32, height: 24, named: "preset-workflow.png", in: tempDirectory)
            let viewModel = makeAppViewModel(
                engine: FakeRenderEngine(),
                editStore: makeInMemoryEditStore()
            )
            viewModel.openImage(url: url)
            try await waitUntil("the source image") { viewModel.sourceImage != nil }

            viewModel.beginCrop()
            let beforeSelection = viewModel.document
            viewModel.selectCropAspectRatio(.sixteenToNine, orientation: .portrait)
            XCTAssertEqual(
                viewModel.document, beforeSelection, "preset selection must remain a draft")
            XCTAssertEqual(viewModel.cropAspectRatio, .sixteenToNine)
            XCTAssertEqual(viewModel.cropOrientation, .portrait)
            XCTAssertTrue(viewModel.cropDraft != CropAdjustments.unitRect)

            viewModel.commitCrop()
            XCTAssertEqual(viewModel.document.crop.aspectRatio, .sixteenToNine)
            XCTAssertEqual(viewModel.document.crop.orientation, .portrait)
            XCTAssertEqual(viewModel.undoDepth, 1)
            viewModel.undo()
            XCTAssertEqual(viewModel.document.crop, .neutral)
            viewModel.redo()
            XCTAssertEqual(viewModel.document.crop.aspectRatio, .sixteenToNine)
            XCTAssertEqual(viewModel.document.crop.orientation, .portrait)
        }

        func testUndoRedoWhileCropIsOpenReseedsDraftBeforeSaveOrCancel() async throws {
            let url = try Fixtures.writeGradientPNG(
                width: 32, height: 24, named: "history-in-crop-workflow.png", in: tempDirectory)
            let viewModel = makeAppViewModel(
                engine: FakeRenderEngine(), editStore: makeInMemoryEditStore())
            viewModel.openImage(url: url)
            try await waitUntil("the source image") { viewModel.sourceImage != nil }

            let committedRect = CGRect(x: 0.1, y: 0.2, width: 0.7, height: 0.6)
            viewModel.beginCrop()
            viewModel.updateCropDraft(committedRect)
            viewModel.commitCrop()
            viewModel.rotateClockwise()
            let rotatedDocument = viewModel.document
            XCTAssertTrue(viewModel.canUndo)

            viewModel.beginCrop()
            viewModel.updateCropDraft(CGRect(x: 0.3, y: 0.1, width: 0.4, height: 0.5))
            viewModel.undo()

            XCTAssertTrue(viewModel.isCropToolActive)
            XCTAssertEqual(viewModel.document.rotation, .zero)
            XCTAssertEqual(viewModel.cropRotation, .zero)
            XCTAssertEqual(viewModel.cropDraft, viewModel.document.crop.normalizedRect)
            XCTAssertNotEqual(viewModel.document, rotatedDocument)

            viewModel.redo()
            XCTAssertTrue(viewModel.isCropToolActive)
            XCTAssertEqual(viewModel.document, rotatedDocument)
            XCTAssertEqual(viewModel.cropRotation, .zero)
            XCTAssertEqual(viewModel.cropDraft, viewModel.document.crop.normalizedRect)

            // Cancel keeps the restored committed history state and cannot put the pre-Undo draft back.
            viewModel.cancelCrop()
            XCTAssertFalse(viewModel.isCropToolActive)
            XCTAssertEqual(viewModel.document, rotatedDocument)

            // Undo again, change the freshly re-seeded draft, and Save it. The old draft must not leak.
            viewModel.undo()
            viewModel.beginCrop()
            let savedRect = CGRect(x: 0.2, y: 0.15, width: 0.5, height: 0.55)
            viewModel.updateCropDraft(savedRect)
            viewModel.commitCrop()
            XCTAssertEqual(viewModel.document.rotation, .zero)
            let savedCrop = try XCTUnwrap(viewModel.document.crop.normalizedRect)
            XCTAssertEqual(savedCrop.origin.x, savedRect.origin.x, accuracy: 0.000001)
            XCTAssertEqual(savedCrop.origin.y, savedRect.origin.y, accuracy: 0.000001)
            XCTAssertEqual(savedCrop.width, savedRect.width, accuracy: 0.000001)
            XCTAssertEqual(savedCrop.height, savedRect.height, accuracy: 0.000001)
        }

        func testSelectingAspectPresetsImmediatelyReshapesTheDraftForBothOrientations() async throws
        {
            let url = try Fixtures.writeGradientPNG(
                width: 32, height: 24, named: "aspect-selection.png", in: tempDirectory)
            let viewModel = makeAppViewModel(
                engine: FakeRenderEngine(), editStore: makeInMemoryEditStore())
            viewModel.openImage(url: url)
            try await waitUntil("the source image") { viewModel.sourceImage != nil }

            viewModel.beginCrop()
            let fullFrame = try XCTUnwrap(viewModel.cropDraft)

            viewModel.selectCropAspectRatio(.square)
            let square = try XCTUnwrap(viewModel.cropDraft)
            XCTAssertNotEqual(square, fullFrame)
            XCTAssertEqual(square.width * 32 / (square.height * 24), 1, accuracy: 0.000001)

            viewModel.selectCropAspectRatio(.fourToFive, orientation: .landscape)
            let landscape = try XCTUnwrap(viewModel.cropDraft)
            XCTAssertEqual(viewModel.cropAspectRatio, .fourToFive)
            XCTAssertEqual(viewModel.cropOrientation, .landscape)
            XCTAssertEqual(
                landscape.width * 32 / (landscape.height * 24), 1.25, accuracy: 0.000001)

            viewModel.selectCropAspectRatio(.fourToFive, orientation: .portrait)
            let portrait = try XCTUnwrap(viewModel.cropDraft)
            XCTAssertEqual(viewModel.cropOrientation, .portrait)
            XCTAssertEqual(
                portrait.width * 32 / (portrait.height * 24), 0.8, accuracy: 0.000001)
            XCTAssertNotEqual(portrait, landscape)
        }

        func testStraightenAndFlipAreDraftedUntilDoneAndCancelRestoresCommittedGeometry()
            async throws
        {
            let url = try Fixtures.writeGradientPNG(
                width: 32, height: 24, named: "geometry-workflow.png", in: tempDirectory)
            let viewModel = makeAppViewModel(
                engine: FakeRenderEngine(), editStore: makeInMemoryEditStore())
            viewModel.openImage(url: url)
            try await waitUntil("the source image") { viewModel.sourceImage != nil }

            viewModel.beginCrop()
            viewModel.setCropStraightenAngle(22.5)
            viewModel.toggleCropFlip(horizontal: true)
            XCTAssertTrue(viewModel.document.crop.isIdentity)
            XCTAssertEqual(viewModel.cropStraightenAngle, 22.5, accuracy: 0.000001)
            XCTAssertTrue(viewModel.cropFlipHorizontal)
            viewModel.cancelCrop()
            XCTAssertTrue(viewModel.document.crop.isIdentity)

            viewModel.beginCrop()
            viewModel.setCropStraightenAngle(-12)
            viewModel.toggleCropFlip(horizontal: false)
            viewModel.commitCrop()
            XCTAssertEqual(viewModel.document.crop.straightenAngle, -12, accuracy: 0.000001)
            XCTAssertTrue(viewModel.document.crop.flipVertical)
            viewModel.undo()
            XCTAssertTrue(viewModel.document.crop.isIdentity)
            viewModel.redo()
            XCTAssertEqual(viewModel.document.crop.straightenAngle, -12, accuracy: 0.000001)
            XCTAssertTrue(viewModel.document.crop.flipVertical)
        }

        /// Covers the LUMO-115 fix directly: while Crop is open, the pixels under the full-source
        /// overlay must come from the same adjusted stage with the composition crop stripped, not the
        /// already-cropped committed render. Asserting on the render *request* handed to the engine
        /// (rather than only `document.crop`) is what the issue's verification plan means by testing
        /// geometry/UI behavior instead of only the normalized rectangle.
        func testReenteringCropRequestsTheFullUncroppedStageAndRestoresOnExit() async throws {
            let url = try Fixtures.writeGradientPNG(
                width: 32, height: 24, named: "reentry.png", in: tempDirectory)
            let fake = FakeRenderEngine()
            let viewModel = makeAppViewModel(
                engine: fake,
                editStore: makeInMemoryEditStore()
            )
            viewModel.openImage(url: url)
            try await waitUntil("the source image") { viewModel.sourceImage != nil }

            let committedRect = CGRect(x: 0.1, y: 0.2, width: 0.5, height: 0.4)
            viewModel.beginCrop()
            viewModel.updateCropDraft(committedRect)
            viewModel.commitCrop()
            let committed = CropAdjustments(normalizedRect: committedRect)
            XCTAssertEqual(viewModel.document.crop, committed)

            // Do not take the re-entry baseline while the commit render is still in flight. Otherwise
            // that older request can be captured after `beginCrop()` and satisfy a count-only wait.
            _ = try await waitForPreviewRequest(
                matching: "the committed crop preview", on: fake
            ) { $0.document.crop == committed }

            let requestsBeforeReentry = await fake.previewRequests.count
            viewModel.beginCrop()
            let reentryRequest = try await waitForPreviewRequest(
                after: requestsBeforeReentry,
                matching: "the uncropped re-entry preview",
                on: fake
            ) { $0.document.crop.isIdentity }
            XCTAssertTrue(
                reentryRequest.document.crop.isIdentity,
                "reopening Crop must render the full source stage, not the already-cropped committed frame"
            )
            XCTAssertEqual(
                viewModel.document.crop, committed,
                "the committed document must be untouched while editing")

            let requestsBeforeCancel = await fake.previewRequests.count
            viewModel.cancelCrop()
            let cancelRequest = try await waitForPreviewRequest(
                after: requestsBeforeCancel,
                matching: "the committed cancel preview",
                on: fake
            ) { $0.document.crop == committed }
            XCTAssertEqual(
                cancelRequest.document.crop, committed,
                "Cancel must restore the committed framing under the overlay"
            )
        }

        func testCommittedCropSurvivesRelaunch() async throws {
            let url = try Fixtures.writeGradientPNG(
                width: 32, height: 24, named: "persisted.png", in: tempDirectory)
            let packageURL = tempDirectory.appendingPathComponent("CropRelaunch.kromoralibrary")
            let firstSession = try PortableLibrarySession(at: packageURL)
            _ = try firstSession.importURLs([url])
            let first = makeAppViewModel(
                engine: FakeRenderEngine(), portablePackageURL: packageURL,
                portableLibrarySession: firstSession
            )
            first.collection.loadPortableAssets(try firstSession.materializedAssets())
            await first.collection.scanCompletion()
            first.collection.setSelection(at: 0)
            first.openActiveCollectionImage()
            try await waitUntil("the first source") { first.sourceImage != nil }
            first.beginCrop()
            first.updateCropDraft(CGRect(x: 0.2, y: 0.1, width: 0.6, height: 0.8))
            first.commitCrop()
            let flushResult = await first.flushPendingWrites()
            XCTAssertEqual(flushResult, .success)
            await first.shutdown()

            let secondSession = try PortableLibrarySession(at: packageURL)
            let second = makeAppViewModel(
                engine: FakeRenderEngine(), portablePackageURL: packageURL,
                portableLibrarySession: secondSession
            )
            second.collection.loadPortableAssets(try secondSession.materializedAssets())
            await second.collection.scanCompletion()
            second.collection.setSelection(at: 0)
            second.openActiveCollectionImage()
            try await waitUntil("the restored crop") {
                second.sourceImage != nil
                    && second.document.crop
                        == CropAdjustments(
                            normalizedRect: CGRect(x: 0.2, y: 0.1, width: 0.6, height: 0.8)
                        )
            }
        }
    }

    extension CropWorkflowTests {
        /// KRMA-1081: perspective values stay transient until Done, survive crop history, and reset
        /// and cancel restore the intended committed values.
        func testPerspectiveDraftCommitCancelResetUndoRedoRoundTrips() async throws {
            let url = try Fixtures.writeGradientPNG(
                width: 32, height: 24, named: "perspective-workflow.png", in: tempDirectory)
            let viewModel = makeAppViewModel(
                engine: FakeRenderEngine(), editStore: makeInMemoryEditStore())
            viewModel.openImage(url: url)
            try await waitUntil("the source image") { viewModel.sourceImage != nil }

            viewModel.beginCrop()
            viewModel.setCropVerticalPerspective(0.35)
            viewModel.setCropHorizontalPerspective(-0.25)
            XCTAssertTrue(
                viewModel.document.crop.isIdentity, "perspective edits must remain a draft")
            XCTAssertEqual(viewModel.cropVerticalPerspective, 0.35)
            XCTAssertEqual(viewModel.cropHorizontalPerspective, -0.25)

            viewModel.commitCrop()
            let committed = CropAdjustments(
                normalizedRect: CropAdjustments.unitRect,
                verticalPerspective: 0.35,
                horizontalPerspective: -0.25
            )
            XCTAssertEqual(viewModel.document.crop, committed)
            viewModel.undo()
            XCTAssertTrue(viewModel.document.crop.isIdentity)
            viewModel.redo()
            XCTAssertEqual(viewModel.document.crop, committed)

            viewModel.beginCrop()
            viewModel.setCropVerticalPerspective(-0.2)
            viewModel.setCropHorizontalPerspective(0.15)
            viewModel.cancelCrop()
            XCTAssertEqual(
                viewModel.document.crop, committed, "Cancel must restore committed perspective")

            viewModel.beginCrop()
            XCTAssertEqual(viewModel.cropVerticalPerspective, 0.35)
            XCTAssertEqual(viewModel.cropHorizontalPerspective, -0.25)
            viewModel.setCropVerticalPerspective(0.2)
            viewModel.setCropHorizontalPerspective(-0.1)
            viewModel.resetCrop()
            XCTAssertEqual(viewModel.cropVerticalPerspective, 0)
            XCTAssertEqual(viewModel.cropHorizontalPerspective, 0)
            XCTAssertEqual(
                viewModel.document.crop, committed, "Reset must remain a draft until Done")
            viewModel.commitCrop()
            XCTAssertTrue(viewModel.document.crop.isIdentity, "Done must persist the reset draft")
        }

    }

#endif

#if os(macOS)
    @MainActor
    final class CropOverlayViewTests: XCTestCase {
        private func makeOverlay() -> CropOverlayView {
            CropOverlayView(
                normalizedRect: CGRect(x: 0, y: 0, width: 1, height: 1),
                imageSize: CGSize(width: 400, height: 300),
                sourceImageSize: CGSize(width: 400, height: 300),
                aspectRatio: .freeform,
                orientation: .automatic,
                straightenAngle: 0,
                pixelAspectRatio: nil,
                onChange: { _ in }
            )
        }

        // KRMA-387: the top-left handle's hit target must sit inside the crop rect (inset by half
        // the hit-target size), not on the boundary where it can be clipped or covered.
        func testHandleHitPositionsAreInsetFromEveryCorner() {
            let overlay = makeOverlay()
            let rect = CGRect(x: 10, y: 20, width: 200, height: 150)
            let inset = overlay.handleHitTargetSize / 2

            XCTAssertEqual(
                overlay.handleHitPosition(.topLeading, in: rect),
                CGPoint(x: rect.minX + inset, y: rect.minY + inset)
            )
            XCTAssertEqual(
                overlay.handleHitPosition(.topTrailing, in: rect),
                CGPoint(x: rect.maxX - inset, y: rect.minY + inset)
            )
            XCTAssertEqual(
                overlay.handleHitPosition(.bottomLeading, in: rect),
                CGPoint(x: rect.minX + inset, y: rect.maxY - inset)
            )
            XCTAssertEqual(
                overlay.handleHitPosition(.bottomTrailing, in: rect),
                CGPoint(x: rect.maxX - inset, y: rect.maxY - inset)
            )
        }

        // A crop rect smaller than the hit-target size must still produce hit positions within the
        // rect's bounds rather than overshooting past the opposite edge.
        func testHandleHitPositionClampsInsetForTinyCropRects() {
            let overlay = makeOverlay()
            let rect = CGRect(x: 0, y: 0, width: 10, height: 8)

            for handle in CropHandle.allCases {
                let point = overlay.handleHitPosition(handle, in: rect)
                XCTAssertGreaterThanOrEqual(point.x, rect.minX)
                XCTAssertLessThanOrEqual(point.x, rect.maxX)
                XCTAssertGreaterThanOrEqual(point.y, rect.minY)
                XCTAssertLessThanOrEqual(point.y, rect.maxY)
            }
        }

        // A press on the visible top-left handle of a full-image crop must resize, not translate.
        // Translation of a unit crop is clamped, so a stolen move gesture looks like a dead handle.
        func testPressOnTopLeftCornerOfFullImageCropResizesRatherThanMoves() {
            let bounds = CGRect(x: 0, y: 0, width: 800, height: 500)
            XCTAssertEqual(
                CropOverlayInteraction.hit(at: .zero, cropRect: bounds, bounds: bounds),
                .resize(.topLeading)
            )
            XCTAssertEqual(
                CropOverlayInteraction.hit(
                    at: CGPoint(x: 8, y: 6), cropRect: bounds, bounds: bounds),
                .resize(.topLeading)
            )
        }

        func testPressInCropInteriorMoves() {
            let bounds = CGRect(x: 0, y: 0, width: 800, height: 500)
            let crop = CGRect(x: 40, y: 30, width: 400, height: 300)
            XCTAssertEqual(
                CropOverlayInteraction.hit(
                    at: CGPoint(x: crop.midX, y: crop.midY), cropRect: crop, bounds: bounds),
                .move
            )
        }

        func testPressOutsideCropAndHandlesIsIgnored() {
            let bounds = CGRect(x: 0, y: 0, width: 800, height: 500)
            let crop = CGRect(x: 200, y: 150, width: 200, height: 150)
            XCTAssertNil(
                CropOverlayInteraction.hit(
                    at: CGPoint(x: 10, y: 10), cropRect: crop, bounds: bounds)
            )
        }

        func testTopLeftHandleHitRectStaysInsideOverlayAndCoversTheVisibleCorner() {
            let bounds = CGRect(x: 0, y: 0, width: 800, height: 500)
            let crop = bounds
            let rect = CropOverlayInteraction.handleHitRect(
                .topLeading, cropRect: crop, bounds: bounds)
            XCTAssertTrue(bounds.contains(rect))
            XCTAssertTrue(
                rect.minX <= crop.minX && rect.maxX >= crop.minX
                    && rect.minY <= crop.minY && rect.maxY >= crop.minY)
            XCTAssertEqual(rect.width, CropOverlayInteraction.handleHitTargetSize)
            XCTAssertEqual(rect.height, CropOverlayInteraction.handleHitTargetSize)
        }
    }
#endif
