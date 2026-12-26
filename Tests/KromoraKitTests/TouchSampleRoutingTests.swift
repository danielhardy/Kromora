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

#if os(iOS)
    import SwiftUI
    import UIKit

    @MainActor
    final class UIKitMaskPointerSurfaceTests: XCTestCase {
        private var events: [MaskNativePointerEvent] = []
        private var modifiers: [EventModifiers] = []

        func testCoalescedSamplesPencilPressureAndPredictionsAreDelivered() {
            let view = makeView()
            let touch = FakeTouch(x: 3, type: .pencil, force: 2)
            let event = FakeEvent(
                coalesced: [FakeTouch(x: 1, type: .pencil, force: 1), touch],
                predicted: [FakeTouch(x: 9, type: .pencil, force: 1)])

            view.touchesBegan([touch], with: event)

            guard case .began(let samples) = events.first else { return XCTFail("no began") }
            XCTAssertEqual(samples.map(\.point.x), [1, 3, 9])
            XCTAssertEqual(samples.map(\.pressure), [0.25, 0.5, 0.25])
            XCTAssertEqual(samples.map(\.isPredicted), [false, false, true])
        }

        func testLiftingKeepsEveryCoalescedSample() {
            let view = makeView()
            let touch = FakeTouch(x: 0)
            view.touchesBegan([touch], with: FakeEvent())
            events = []

            view.touchesEnded(
                [touch],
                with: FakeEvent(coalesced: [FakeTouch(x: 1), FakeTouch(x: 2), FakeTouch(x: 3)]))

            guard events.count == 2, case .dragged(let dragged) = events[0],
                case .ended(let last) = events[1]
            else { return XCTFail("expected a drag, then an end") }
            XCTAssertEqual(dragged.map(\.point.x), [1, 2])
            XCTAssertEqual(last?.point.x, 3)
            XCTAssertNil(last?.pressure)
        }

        func testModifiersComeFromTheTouchEvent() {
            let view = makeView()

            view.touchesBegan(
                [FakeTouch(x: 0)], with: FakeEvent(flags: [.shift, .alternate, .alphaShift]))

            XCTAssertEqual(modifiers, [[.shift, .option, .capsLock]])
        }

        func testCancellationEndsTheStrokeAndTheNextTouchStartsAnother() {
            let view = makeView()
            let first = FakeTouch(x: 0)
            view.touchesBegan([first], with: FakeEvent())
            view.touchesCancelled([first], with: FakeEvent())
            view.touchesBegan([FakeTouch(x: 1)], with: FakeEvent())

            guard events.count == 3, case .cancelled = events[1], case .began = events[2]
            else { return XCTFail("expected began, cancelled, began") }
        }

        func testDisabledSurfaceStaysQuietForTheRestOfTheStroke() {
            let view = makeView()
            let touch = FakeTouch(x: 0)
            view.touchesBegan([touch], with: FakeEvent())
            view.isInteractive = false
            view.touchesMoved([touch], with: FakeEvent())
            view.touchesEnded([touch], with: FakeEvent())

            XCTAssertEqual(events.count, 1)
        }

        private func makeView() -> MaskPointerUIView {
            let view = MaskPointerUIView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
            view.isInteractive = true
            view.onPointer = { [unowned self] event, held in
                events.append(event)
                modifiers.append(held)
            }
            return view
        }
    }

    private final class FakeTouch: UITouch {
        private let x: CGFloat
        private let fakeType: UITouch.TouchType
        private let fakeForce: CGFloat

        init(x: CGFloat, type: UITouch.TouchType = .direct, force: CGFloat = 0) {
            self.x = x
            fakeType = type
            fakeForce = force
            super.init()
        }

        override var type: UITouch.TouchType { fakeType }
        override var force: CGFloat { fakeForce }
        override var maximumPossibleForce: CGFloat { 4 }
        override var timestamp: TimeInterval { TimeInterval(x) }
        override func location(in view: UIView?) -> CGPoint { CGPoint(x: x, y: 0) }
    }

    private final class FakeEvent: UIEvent {
        private let coalesced: [UITouch]?
        private let predicted: [UITouch]
        private let flags: UIKeyModifierFlags

        init(
            coalesced: [UITouch]? = nil, predicted: [UITouch] = [],
            flags: UIKeyModifierFlags = []
        ) {
            self.coalesced = coalesced
            self.predicted = predicted
            self.flags = flags
            super.init()
        }

        override var modifierFlags: UIKeyModifierFlags { flags }
        override func coalescedTouches(for touch: UITouch) -> [UITouch]? { coalesced }
        override func predictedTouches(for touch: UITouch) -> [UITouch]? { predicted }
    }
#endif
