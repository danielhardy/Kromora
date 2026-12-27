import XCTest

@testable import KromoraKit

final class SliderEditingSequenceTests: XCTestCase {
    private let start = ContinuousClock.now

    func testOrderedCallbacksKeepTheirOwnEnd() {
        var sequence = SliderEditingSequence()
        sequence.report(true, isEditing: false, at: start)
        XCTAssertFalse(sequence.endsWhenSettled)
        sequence.report(false, isEditing: true, at: start + .milliseconds(20))
        XCTAssertFalse(sequence.endsWhenSettled)
        // A quick second drag follows a matched end, so it still reports its own.
        sequence.report(true, isEditing: false, at: start + .milliseconds(30))
        XCTAssertFalse(sequence.endsWhenSettled)
    }

    func testAnEndJustBeforeItsStartLeavesTheDragToSettle() {
        var sequence = SliderEditingSequence()
        sequence.report(false, isEditing: false, at: start)
        sequence.report(true, isEditing: false, at: start + .milliseconds(5))
        XCTAssertTrue(sequence.endsWhenSettled)
    }

    func testAnUnrelatedEarlierEndDoesNotMarkTheNextDrag() {
        var sequence = SliderEditingSequence()
        sequence.report(false, isEditing: false, at: start)
        sequence.report(true, isEditing: false, at: start + .seconds(1))
        XCTAssertFalse(sequence.endsWhenSettled)
    }

    func testARealEndClosesAnInvertedDrag() {
        var sequence = SliderEditingSequence()
        sequence.report(false, isEditing: false, at: start)
        sequence.report(true, isEditing: false, at: start + .milliseconds(5))
        sequence.report(false, isEditing: true, at: start + .milliseconds(400))
        XCTAssertFalse(sequence.endsWhenSettled)
    }
}
