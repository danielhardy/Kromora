import CoreGraphics
import XCTest

@testable import KromoraKit

final class TouchSampleRoutingTests: XCTestCase {
    func testActualSamplesReplacePredictionsWithoutPersistingPredictedValues() {
        let firstPrediction = sample(10, predicted: true)
        let first = MaskNativePointerEvent.dragged([sample(1), firstPrediction])
        XCTAssertEqual(first.actualSamples.map(\.point.x), [1])
        let replacement = MaskNativePointerEvent.dragged([sample(2), sample(20, predicted: true)])
        XCTAssertEqual(replacement.actualSamples.map(\.point.x), [2])
        XCTAssertTrue(replacement.actualSamples.allSatisfy { !$0.isPredicted })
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

            guard events.count == 3, case .dragged(let dragged) = events[0],
                case .ended(let last) = events[1], case .exited = events[2]
            else { return XCTFail("expected a drag, an end, then an exit") }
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

            guard events.count == 4, case .cancelled = events[1], case .exited = events[2],
                case .began = events[3]
            else { return XCTFail("expected began, cancelled, exited, began") }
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

        func testSecondFingerCancelsFingerStrokeAndEmitsNavigation() {
            let view = makeView()
            let finger = FakeTouch(x: 10)
            let second = FakeTouch(x: 30)
            view.touchesBegan([finger], with: FakeEvent())
            view.touchesBegan([second], with: FakeEvent())
            second.move(to: 50)
            view.touchesMoved([finger, second], with: FakeEvent())
            XCTAssertTrue(events.contains { if case .cancelled = $0 { true } else { false } })
            XCTAssertTrue(events.contains { if case .translated = $0 { true } else { false } })
            XCTAssertTrue(events.contains { if case .magnified = $0 { true } else { false } })
        }

        func testPencilTakesOverFingerAndPencilOnlyFingerPairNavigates() {
            var view = makeView()
            let finger = FakeTouch(x: 10)
            view.touchesBegan([finger], with: FakeEvent())
            let pencil = FakeTouch(x: 20, type: .pencil, force: 1)
            view.touchesBegan([pencil], with: FakeEvent())
            XCTAssertTrue(events.contains { if case .cancelled = $0 { true } else { false } })
            XCTAssertTrue(
                events.contains {
                    if case .began(let values) = $0 { values.first?.pressure != nil } else { false }
                })
            events = []
            view.touchesBegan([FakeTouch(x: 30)], with: FakeEvent())
            XCTAssertFalse(events.contains { if case .cancelled = $0 { true } else { false } })
            XCTAssertFalse(events.contains { if case .translated = $0 { true } else { false } })
            XCTAssertFalse(events.contains { if case .magnified = $0 { true } else { false } })

            events = []
            view = viewForPolicy(makeView(), .pencilOnly)
            let first = FakeTouch(x: 0)
            let second = FakeTouch(x: 10)
            view.touchesBegan([first], with: FakeEvent())
            view.touchesBegan([second], with: FakeEvent())
            second.move(to: 30)
            view.touchesMoved([first, second], with: FakeEvent())
            XCTAssertFalse(events.contains { if case .began = $0 { true } else { false } })
            XCTAssertTrue(events.contains { if case .translated = $0 { true } else { false } })
            XCTAssertTrue(events.contains { if case .magnified = $0 { true } else { false } })
        }

        func testPencilOnlySingleFingerNavigatesWithoutStartingAStroke() {
            let view = viewForPolicy(makeView(), .pencilOnly)
            let finger = FakeTouch(x: 5)
            view.touchesBegan([finger], with: FakeEvent())
            finger.move(to: 12)
            view.touchesMoved([finger], with: FakeEvent())
            XCTAssertFalse(events.contains { if case .began = $0 { true } else { false } })
            XCTAssertTrue(
                events.contains {
                    if case .translated(let value) = $0 { value.delta.width == 7 } else { false }
                })
        }

        func testPencilStartsANewStrokeWhileAPalmStillRests() {
            let view = makeView()
            let palm = FakeTouch(x: 10)
            view.touchesBegan([palm], with: FakeEvent())
            let first = FakeTouch(x: 20, type: .pencil, force: 1)
            view.touchesBegan([first], with: FakeEvent())
            view.touchesEnded([first], with: FakeEvent())
            events = []

            view.touchesBegan([FakeTouch(x: 40, type: .pencil, force: 1)], with: FakeEvent())

            XCTAssertEqual(beganCount, 1)
        }

        func testPencilTakesOverATwoFingerGesture() {
            let view = makeView()
            let first = FakeTouch(x: 0)
            let second = FakeTouch(x: 10)
            view.touchesBegan([first], with: FakeEvent())
            view.touchesBegan([second], with: FakeEvent())
            events = []

            let pencil = FakeTouch(x: 30, type: .pencil, force: 1)
            view.touchesBegan([pencil], with: FakeEvent())
            pencil.move(to: 35)
            view.touchesMoved([pencil], with: FakeEvent())

            XCTAssertEqual(beganCount, 1)
            XCTAssertEqual(magnificationPhases, [.ended])
            XCTAssertTrue(translations.isEmpty)
            XCTAssertTrue(events.contains { if case .dragged = $0 { true } else { false } })
        }

        func testFingersLandingTogetherPanAndZoomWhenOnlyPencilDraws() {
            let view = viewForPolicy(makeView(), .pencilOnly)
            let first = FakeTouch(x: 0)
            let second = FakeTouch(x: 10)
            view.touchesBegan([first, second], with: FakeEvent())
            first.move(to: 4)
            second.move(to: 24)
            view.touchesMoved([first, second], with: FakeEvent())

            XCTAssertEqual(beganCount, 0)
            XCTAssertEqual(magnificationPhases, [.began, .changed])
            XCTAssertEqual(magnificationFactors.last, 2)
            XCTAssertEqual(translations.map(\.width), [9])
        }

        func testFingersLiftingTogetherLeaveNoTouchBehind() {
            let view = viewForPolicy(makeView(), .pencilOnly)
            let first = FakeTouch(x: 0)
            let second = FakeTouch(x: 10)
            view.touchesBegan([first, second], with: FakeEvent())
            view.touchesEnded([first, second], with: FakeEvent())
            events = []

            view.touchesBegan([FakeTouch(x: 30, type: .pencil, force: 1)], with: FakeEvent())

            XCTAssertEqual(beganCount, 1)
        }

        func testAFingerThatLandedDuringAPencilStrokeDoesNotBlockLaterFingerDrawing() {
            let view = makeView()
            let pencil = FakeTouch(x: 20, type: .pencil, force: 1)
            view.touchesBegan([pencil], with: FakeEvent())
            view.touchesBegan([FakeTouch(x: 60)], with: FakeEvent())
            view.touchesEnded([pencil], with: FakeEvent())
            events = []

            view.touchesBegan([FakeTouch(x: 5)], with: FakeEvent())

            XCTAssertEqual(beganCount, 1)
        }

        func testLiftingOneOfThreeFingersDoesNotJumpTheCanvas() {
            let view = makeView()
            let first = FakeTouch(x: 0)
            let second = FakeTouch(x: 10)
            let third = FakeTouch(x: 90)
            view.touchesBegan([first], with: FakeEvent())
            view.touchesBegan([second], with: FakeEvent())
            view.touchesBegan([third], with: FakeEvent())
            events = []

            view.touchesEnded([first], with: FakeEvent())

            XCTAssertTrue(translations.allSatisfy { $0 == .zero })
            XCTAssertTrue(magnificationFactors.allSatisfy { $0 == 1 })
        }

        private var beganCount: Int {
            events.filter { if case .began = $0 { true } else { false } }.count
        }

        private var translations: [CGSize] {
            events.compactMap { if case .translated(let value) = $0 { value.delta } else { nil } }
        }

        private var magnifications: [MaskNativeMagnification] {
            events.compactMap { if case .magnified(let value) = $0 { value } else { nil } }
        }

        private var magnificationPhases: [MaskNativeMagnification.Phase] {
            magnifications.map(\.phase)
        }

        private var magnificationFactors: [Double] { magnifications.map(\.factor) }

        private func viewForPolicy(_ view: MaskPointerUIView, _ policy: MobileDrawingPolicy)
            -> MaskPointerUIView
        {
            view.policy = policy
            return view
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
        private var x: CGFloat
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
        func move(to x: CGFloat) { self.x = x }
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
