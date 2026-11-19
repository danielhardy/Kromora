import Foundation
import XCTest

@testable import KromoraKit

final class TemperatureSliderMappingTests: XCTestCase {
    func testRAWMappingIsLinearToTheBreakpointThenLogarithmic() {
        let mapping = TemperatureSliderMapping(kelvinRange: 2000...50000)

        XCTAssertEqual(mapping.sliderPosition(for: 2000), 0)
        XCTAssertEqual(mapping.sliderPosition(for: 50000), 1, accuracy: 1e-12)
        XCTAssertEqual(mapping.sliderPosition(for: 7000), 0.5, accuracy: 1e-12)
        XCTAssertEqual(mapping.sliderPosition(for: 4500), 0.25, accuracy: 1e-12)
        XCTAssertEqual(
            mapping.sliderPosition(for: 8000), 0.5 + 0.5 * log(2.0) / log(44.0), accuracy: 1e-12)
        XCTAssertEqual(mapping.kelvinValue(for: 0), 2000)
        XCTAssertEqual(mapping.kelvinValue(for: 1), 50000)
        XCTAssertEqual(mapping.kelvinValue(for: 0.5), 7000, accuracy: 1e-9)
    }

    func testRepresentativeKelvinValuesRoundTripExactlyEnoughForEditing() {
        let mapping = TemperatureSliderMapping(kelvinRange: 2000...50000)

        for kelvin in [2000.0, 2000.25, 6500.0, 7000.0, 7000.5, 10000.0, 49999.75, 50000.0] {
            let position = mapping.sliderPosition(for: kelvin)
            XCTAssertTrue((0...1).contains(position))
            XCTAssertEqual(
                mapping.kelvinValue(for: position), kelvin, accuracy: 1e-9, "\(kelvin) K")
        }
    }

    func testMappingIsMonotonicAndContinuousAtTheBreakpoint() {
        let mapping = TemperatureSliderMapping(kelvinRange: 2000...50000)
        let values = [2000.0, 6999.0, 7000.0, 7000.001, 10000.0, 50000.0]
        let positions = values.map(mapping.sliderPosition(for:))

        for pair in zip(positions, positions.dropFirst()) {
            XCTAssertLessThan(pair.0, pair.1)
        }
        XCTAssertLessThan(positions[3] - positions[2], 0.000001, "no jump at 7,000 K")

        var previous = -1.0
        for kelvin in stride(from: 2000.0, through: 50000.0, by: 250) {
            let position = mapping.sliderPosition(for: kelvin)
            XCTAssertGreaterThan(position, previous)
            previous = position
        }
    }

    func testStandardImageRangeSharesTheMappingWithoutChangingItsUpperBound() {
        let mapping = TemperatureSliderMapping(kelvinRange: AdjustmentControl.temperature.range)

        XCTAssertEqual(mapping.kelvinRange.upperBound, 11000)
        XCTAssertEqual(
            mapping.kelvinValue(for: mapping.sliderPosition(for: 6500)), 6500, accuracy: 1e-9)
        XCTAssertEqual(mapping.sliderPosition(for: 10000), log(5) / log(5.5), accuracy: 1e-12)
    }

    func testColorReadoutsRoundGlobalTemperatureAndTintWithoutChangingTheValues() {
        XCTAssertEqual(ColorSettingFormatting.temperature(5842.2), "5842 K")
        XCTAssertEqual(ColorSettingFormatting.tint(14.04), "+14")
        // Mask-local readouts show their full hundredth-level precision (KRMA-503).
        XCTAssertEqual(LocalAdjustmentControl.temperature.readout(6500.4), "6500.40 K")
    }
}
