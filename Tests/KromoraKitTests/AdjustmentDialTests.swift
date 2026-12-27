import XCTest
@testable import KromoraKit

final class AdjustmentDialTests: XCTestCase {
    func testFixedRangePositionMappingAndNeutralSnap() {
        XCTAssertEqual(
            AdjustmentDialMapping.value(at: 0, width: 200, in: -5...5, neutral: 0), -5
        )
        XCTAssertEqual(
            AdjustmentDialMapping.value(at: 200, width: 200, in: -5...5, neutral: 0), 5
        )
        XCTAssertEqual(
            AdjustmentDialMapping.value(at: 98, width: 200, in: -5...5, neutral: 0), 0
        )
        XCTAssertEqual(
            AdjustmentDialMapping.value(at: 120, width: 200, in: -5...5, neutral: 0), 1
        )
    }

    func testZeroWidthMapsToNeutralAndPositionIsClamped() {
        XCTAssertEqual(
            AdjustmentDialMapping.value(at: 10, width: 0, in: -5...5, neutral: 0), 0
        )
        XCTAssertEqual(
            AdjustmentDialMapping.value(at: -10, width: 100, in: -5...5, neutral: 0), -5
        )
        XCTAssertEqual(
            AdjustmentDialMapping.value(at: 110, width: 100, in: -5...5, neutral: 0), 5
        )
    }

    func testExistingControlListsSupplyRangeNeutralAndTitles() {
        XCTAssertEqual(LightControl.allCases.map(\.title),
                       ["Exposure", "Contrast", "Highlights", "Shadows", "Whites", "Blacks"])
        XCTAssertTrue(LightControl.allCases.allSatisfy { $0.range.contains($0.neutral) })
        XCTAssertTrue(ColorGlobalControl.allCases.allSatisfy { $0.range.contains($0.neutral) })
        XCTAssertTrue(EffectsControl.allCases.allSatisfy { $0.range.contains($0.neutral) })
    }

    func testTypedEntryRejectsOutOfRangeAndLeavesUnchangedInputAlone() {
        let entry = SliderValueEntry(range: -5...5, fractionDigits: 2)
        XCTAssertEqual(entry.change(from: "5.1", startingText: "0", current: 0),
                       .failure(.outOfRange(lower: "-5", upper: "5")))
        XCTAssertEqual(entry.change(from: "0", startingText: "0", current: 0), .success(nil))
        XCTAssertEqual(entry.change(from: "2.5", startingText: "0", current: 0), .success(2.5))
    }
}
