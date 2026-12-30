import Foundation

/// The colour vocabulary used by photographic slider tracks.
///
/// These are deliberately *descriptions of the adjustment*, rather than the colour of the current
/// image: a slider needs to explain its available direction before it has a pixel to sample. Every
/// ramp spans the entire knob travel and is muted outside the active `SliderFill` span; the neutral
/// marker therefore remains useful at zero/as-shot while either end still advertises its result.
///
/// - `temperature`: cool blue → daylight neutral → amber. This is used for both RAW and local
///   Kelvin controls as well as the standard-image, slider-mapped temperature control.
/// - `tint`: green → neutral → magenta.
/// - `saturation` and `vibrance`: restrained/chroma-reduced → neutral → increasingly vivid. They
///   are intentionally not photo previews; the ramp communicates chroma direction without
///   suggesting that any one hue will be added to an image.
/// - `hue`: the continuous colour wheel, appropriate only where the value itself is an absolute
///   hue. Controls whose effect has no honest colour direction stay `.neutral`.
enum SliderTrackStyle: Equatable, Sendable {
    case neutral
    case temperature
    case tint
    case saturation
    case vibrance
    case hue
    /// Local hue ramp around a channel centre. `center` and `halfSpan` are fractions of the hue
    /// wheel (0…1), matching the mixer kernel's photographic endpoint range.
    case localizedHue(center: Double, halfSpan: Double)
    /// Gray through a soft channel colour to a fully saturated swatch at `hue` (0…1).
    case channelSaturation(hue: Double)
}

/// One color of a slider ramp, described without a UI framework. Each platform builds its own
/// color type from it, in the color space that platform's controls have always drawn in.
enum SliderRampColor: Equatable, Sendable {
    /// A named system color, so the hue wheel follows the platform's own palette.
    enum System: Equatable, Sendable {
        case red, yellow, green, cyan, blue, purple
    }

    case rgb(Double, Double, Double)
    /// `hue` is already wrapped into 0..<1.
    case hsb(hue: Double, saturation: Double, brightness: Double)
    case system(System)
}

struct SliderRampStop: Equatable, Sendable {
    let color: SliderRampColor
    let location: Double
}

extension SliderTrackStyle {
    /// The one definition of the ramps drawn by the Mac slider, the iOS slider and the dial.
    /// Empty for `.neutral`. `neutralFraction` is where the control's neutral sits on the track.
    func rampStops(neutralFraction: Double) -> [SliderRampStop] {
        typealias RampColor = SliderRampColor
        func hue(_ hue: Double, _ saturation: Double, _ brightness: Double) -> RampColor {
            .hsb(hue: hue - floor(hue), saturation: saturation, brightness: brightness)
        }
        func stops(_ pairs: [(RampColor, Double)]) -> [SliderRampStop] {
            pairs.map { SliderRampStop(color: $0.0, location: $0.1) }
        }
        let neutral = min(max(neutralFraction, 0), 1)
        func threePart(
            _ lower: RampColor, _ middle: RampColor, _ upper: RampColor
        ) -> [SliderRampStop] {
            if neutral <= 0 { return stops([(middle, 0), (upper, 1)]) }
            if neutral >= 1 { return stops([(lower, 0), (middle, 1)]) }
            return stops([(lower, 0), (middle, neutral), (upper, 1)])
        }
        func intensity(
            _ reduced: RampColor, _ middle: RampColor, _ vividFirst: RampColor,
            _ vividLast: RampColor
        ) -> [SliderRampStop] {
            if neutral <= 0 { return stops([(middle, 0), (vividFirst, 0.55), (vividLast, 1)]) }
            if neutral >= 1 { return stops([(reduced, 0), (middle, 1)]) }
            return stops([
                (reduced, 0), (middle, neutral),
                (vividFirst, neutral + (1 - neutral) * 0.55), (vividLast, 1),
            ])
        }
        switch self {
        case .neutral:
            return []
        case .temperature:
            return threePart(.rgb(0.08, 0.38, 0.88), .rgb(0.56, 0.65, 0.74), .rgb(1.00, 0.50, 0.08))
        case .tint:
            return threePart(.rgb(0.10, 0.72, 0.30), .rgb(0.62, 0.68, 0.64), .rgb(0.94, 0.16, 0.62))
        case .saturation:
            return intensity(
                .rgb(0.28, 0.34, 0.40), .rgb(0.55, 0.62, 0.66),
                .rgb(0.00, 0.84, 0.66), .rgb(0.96, 0.38, 0.16))
        case .vibrance:
            return intensity(
                .rgb(0.30, 0.32, 0.40), .rgb(0.55, 0.60, 0.68),
                .rgb(0.06, 0.62, 0.98), .rgb(0.90, 0.14, 0.76))
        case .hue:
            let wheel: [SliderRampColor.System] = [.red, .yellow, .green, .cyan, .blue, .purple, .red]
            return stops(wheel.enumerated().map { (.system($0.element), Double($0.offset) / 6) })
        case .localizedHue(let center, let halfSpan):
            let span = max(halfSpan, 0.001)
            return stops([-1, -0.5, 0, 0.5, 1].map {
                (hue(center + span * $0, 0.9, 0.92), ($0 + 1) / 2)
            })
        case .channelSaturation(let channel):
            return threePart(
                .rgb(0.40, 0.40, 0.42), hue(channel, 0.38, 0.78), hue(channel, 0.95, 0.92))
        }
    }
}
