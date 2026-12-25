import XCTest

@testable import KromoraKit

/// The write sequences the iOS system slider produces, as recorded on the simulator (KRMA-1338).
final class SliderWriteFilterTests: XCTestCase {
    private let range = -4.0...4.0

    /// A touch that moves nothing writes the current value back, rounded through `Float`.
    func testATouchThatMovesNothingIsNotAWrite() {
        var filter = SliderWriteFilter()
        let seed = 3.8213245
        XCTAssertFalse(filter.accepts(seed, current: seed, in: range))
        XCTAssertFalse(filter.accepts(Double(Float(seed)), current: seed, in: range))
    }

    func testADragIsAccepted() {
        var filter = SliderWriteFilter()
        XCTAssertTrue(filter.accepts(0.29, current: 0, in: range))
        XCTAssertTrue(filter.accepts(0.48, current: 0.29, in: range))
    }

    /// A double tap on the thumb resets first, then the slider writes the value it still holds.
    func testTheStaleWriteAfterAResetIsRejected() {
        var filter = SliderWriteFilter()
        filter.didReset(from: 2.791322708129883)

        XCTAssertFalse(filter.accepts(2.791322708129883, current: 0, in: range))
        XCTAssertTrue(filter.accepts(1.5, current: 0, in: range), "a real drag still lands")
        XCTAssertTrue(
            filter.accepts(2.791322708129883, current: 1.5, in: range),
            "and may return to the value the reset replaced")
    }

    /// A double tap on the track resets after the gesture, so nothing stale follows it.
    func testTheReplacedValueIsForgottenWhenTheGestureEnds() {
        var filter = SliderWriteFilter()
        filter.didReset(from: 2)
        filter.editingEnded()

        XCTAssertTrue(filter.accepts(2, current: 0, in: range))
    }
}
