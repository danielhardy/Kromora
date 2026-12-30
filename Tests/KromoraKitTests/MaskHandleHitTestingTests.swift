import CoreGraphics
import XCTest

@testable import KromoraKit

@MainActor
final class MaskHandleHitTestingTests: TempDirectoryTestCase {
    /// A 400 pt square canvas showing a square photo, so source 0.5 is viewport 200.
    private let transform = CanvasMaskTransform(
        sourceSize: CGSize(width: 400, height: 400), crop: .neutral,
        navigation: CanvasNavigation(), viewportSize: CGSize(width: 400, height: 400),
        backingScale: 1)

    /// Radius 24 pt: the center, edge and inner-feather targets all overlap under a finger.
    private let small = RadialGradientDefinition(
        center: CGPoint(x: 0.5, y: 0.5), horizontalRadius: 0.06, verticalRadius: 0.06,
        feather: 0.5)

    func testTouchTakesTheNearestRadialHandleWhereTargetsOverlap() throws {
        let edge = try point(on: small, parameter: 0, scale: 1)
        let inner = try point(on: small, parameter: 0, scale: 0.5)

        XCTAssertEqual(radial(.touch, at: edge), .horizontalRadius)
        XCTAssertEqual(radial(.touch, at: inner), .innerBoundary)
        XCTAssertEqual(radial(.touch, at: CGPoint(x: 200, y: 200)), .center)
    }

    func testPointerKeepsPriorityOrderForRadialHandles() throws {
        let inner = try point(on: small, parameter: 0, scale: 0.5)

        XCTAssertEqual(radial(.pointer, at: inner), .center)
        XCTAssertNil(radial(.pointer, at: CGPoint(x: 350, y: 350)))
    }

    func testLinearRotationKnobKeepsPriorityOverTheCenterBarItSitsOn() throws {
        let definition = LinearGradientDefinition(
            zeroStrengthPoint: CGPoint(x: 0.25, y: 0.5),
            fullStrengthPoint: CGPoint(x: 0.75, y: 0.5))
        for handles in [MaskHandleHitTesting.pointer, .touch] {
            func hit(_ x: CGFloat, _ y: CGFloat) -> MaskInteractionState.LinearHandle? {
                handles.linearHandle(
                    at: CGPoint(x: x, y: y), definition: definition, transform: transform)
            }
            XCTAssertEqual(hit(200, 238), .rotation)
            XCTAssertEqual(hit(200, 200), .center)
            XCTAssertEqual(hit(100, 200), .zeroStrength)
            XCTAssertEqual(hit(300, 200), .fullStrength)
            XCTAssertNil(hit(150, 40))
        }
    }

    func testOnlyTouchTreatsAShortCreationDragAsAStrayTap() {
        let start = CGPoint(x: 100, y: 100)

        XCTAssertTrue(MaskHandleHitTesting.touch.isStrayTap(from: start, to: start))
        XCTAssertFalse(
            MaskHandleHitTesting.touch.isStrayTap(from: start, to: CGPoint(x: 120, y: 100)))
        XCTAssertFalse(MaskHandleHitTesting.pointer.isStrayTap(from: start, to: start))
    }

    #if os(macOS)
    func testAnInterruptedStrokeKeepsAPendingLinearGradient() throws {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        viewModel.createMask(.linear)
        let pending = try XCTUnwrap(viewModel.maskInteractionState.draftLayer)

        viewModel.beginMaskGesture(at: CGPoint(x: 0.2, y: 0.2))
        viewModel.interruptMaskGesture()

        XCTAssertTrue(viewModel.maskInteractionState.linearCreationPending)
        XCTAssertEqual(viewModel.maskInteractionState.draftLayer, pending)
        XCTAssertEqual(viewModel.maskInteractionState.selectedLayerID, pending.id)
        XCTAssertTrue(viewModel.document.localAdjustments.isEmpty)
        viewModel.cancelMaskGesture()
        XCTAssertFalse(viewModel.maskInteractionState.hasDraft)
    }

    func testAnInterruptedStrokeKeepsAPendingRadialGradient() {
        let viewModel = makeAppViewModel(engine: FakeRenderEngine())
        viewModel.createMask(.radial)
        let before = viewModel.document

        viewModel.beginMaskGesture(at: CGPoint(x: 0.2, y: 0.2))
        viewModel.interruptMaskGesture()

        XCTAssertTrue(viewModel.maskInteractionState.radialCreationPending)
        XCTAssertFalse(viewModel.maskInteractionState.hasDraft)
        XCTAssertEqual(viewModel.document, before)
    }
    #endif

    private func radial(
        _ handles: MaskHandleHitTesting, at point: CGPoint
    ) -> MaskInteractionState.RadialHandle? {
        handles.radialHandle(at: point, definition: small, transform: transform)
    }

    private func point(
        on definition: RadialGradientDefinition, parameter: Double, scale: Double
    ) throws -> CGPoint {
        try XCTUnwrap(
            MaskHandleHitTesting.radialGuidePoint(
                definition: definition, parameter: parameter, scale: scale, transform: transform))
    }
}
