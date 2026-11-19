import Foundation

/// The non-linear position/value mapping shared by every photographic temperature slider.
///
/// Kelvin is a physical value, but a linear Kelvin track spends most of its travel above the
/// useful photographic range. The RAW 2,000...50,000 K range uses a piecewise scale (linear to
/// 7,000 K over the left half, logarithmic above); narrower ranges use a full-range logarithm.
/// Both have an exact, reversible path to the upper bound. The mapping is pure so it can be
/// exercised without constructing an AppKit or SwiftUI control.
struct TemperatureSliderMapping: Equatable, Sendable {
    let kelvinRange: ClosedRange<Double>

    /// The AppKit slider's normalized coordinate. The model-facing value remains Kelvin.
    static let sliderRange: ClosedRange<Double> = 0...1

    init(kelvinRange: ClosedRange<Double>) {
        precondition(
            kelvinRange.lowerBound > 0 && kelvinRange.upperBound > kelvinRange.lowerBound,
            "Temperature slider ranges must be positive and increasing"
        )
        self.kelvinRange = kelvinRange
    }

    /// The RAW white-balance range that uses the piecewise Lightroom-style scale.
    static let rawKelvinRange: ClosedRange<Double> = 2000...50000

    /// RAW scale breakpoint: 2,000...7,000 K is linear over the left half of the track.
    private static let rawBreakpoint = 7000.0
    private static let rawLogScale = 1000.0

    private var usesPiecewiseScale: Bool { kelvinRange == Self.rawKelvinRange }

    private var rawLogSpan: Double {
        log(1 + (kelvinRange.upperBound - Self.rawBreakpoint) / Self.rawLogScale)
    }

    /// Convert a Kelvin value to the normalized physical slider position.
    func sliderPosition(for kelvin: Double) -> Double {
        let value = kelvin.clamped(to: kelvinRange)
        guard usesPiecewiseScale else {
            return log(value / kelvinRange.lowerBound)
                / log(kelvinRange.upperBound / kelvinRange.lowerBound)
        }
        if value <= Self.rawBreakpoint {
            return (value - kelvinRange.lowerBound) / 10000
        }
        return 0.5 + 0.5 * log(1 + (value - Self.rawBreakpoint) / Self.rawLogScale) / rawLogSpan
    }

    /// Convert a normalized slider position back to Kelvin.
    func kelvinValue(for sliderPosition: Double) -> Double {
        let position = sliderPosition.clamped(to: Self.sliderRange)
        guard usesPiecewiseScale else {
            return kelvinRange.lowerBound
                * pow(kelvinRange.upperBound / kelvinRange.lowerBound, position)
        }
        if position >= 1 { return kelvinRange.upperBound }
        if position <= 0.5 { return kelvinRange.lowerBound + position * 10000 }
        let kelvin =
            Self.rawBreakpoint
            + Self.rawLogScale * (exp((position - 0.5) / 0.5 * rawLogSpan) - 1)
        return kelvin.clamped(to: kelvinRange)
    }
}

extension Comparable {
    fileprivate func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}
