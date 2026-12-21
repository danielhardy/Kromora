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
