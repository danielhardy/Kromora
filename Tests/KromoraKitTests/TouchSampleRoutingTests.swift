import CoreGraphics
import XCTest

@testable import KromoraKit

final class TouchSampleRoutingTests: XCTestCase {
    func testActualSamplesReplacePredictionsWithoutPersistingPredictedValues() {
        let firstPrediction = sample(10, predicted: true)
        var buffer = MaskPointerSampleBuffer()
        buffer.replace(actual: [sample(1)], predicted: [firstPrediction])
        XCTAssertEqual(buffer.actual.map(\.point.x), [1])
        XCTAssertEqual(buffer.predicted.map(\.point.x), [10])

        buffer.replace(actual: [sample(2), sample(3)], predicted: [sample(20, predicted: true)])
        XCTAssertEqual(buffer.actual.map(\.point.x), [1, 2, 3])
        XCTAssertEqual(buffer.predicted.map(\.point.x), [20])
        XCTAssertTrue(buffer.actual.allSatisfy { !$0.isPredicted })
    }

    func testClearingAnInterruptedStrokeDropsActualAndPredictedSamples() {
        var buffer = MaskPointerSampleBuffer()
        buffer.replace(actual: [sample(1)], predicted: [sample(2, predicted: true)])
        buffer.clear()
        XCTAssertTrue(buffer.actual.isEmpty)
        XCTAssertTrue(buffer.predicted.isEmpty)
    }

    func testPencilOnlyPolicyLeavesFingerForNavigation() {
        XCTAssertTrue(MobileDrawingPolicy.fingerAndPencil.draws(isPencil: false))
        XCTAssertTrue(MobileDrawingPolicy.pencilOnly.draws(isPencil: true))
        XCTAssertFalse(MobileDrawingPolicy.pencilOnly.draws(isPencil: false))
    }

    func testPressureAndTimeArePreservedForActualSamples() {
        let value = MaskNativePointerSample(
            point: CGPoint(x: 0.25, y: 0.75), pressure: 0.62, time: 12.5)
        XCTAssertEqual(value.pressure, 0.62)
        XCTAssertEqual(value.time, 12.5)
        XCTAssertFalse(value.isPredicted)
    }

    private func sample(_ x: CGFloat, predicted: Bool = false) -> MaskNativePointerSample {
        MaskNativePointerSample(
            point: CGPoint(x: x, y: 0), pressure: nil, time: TimeInterval(x), isPredicted: predicted
        )
    }
}
