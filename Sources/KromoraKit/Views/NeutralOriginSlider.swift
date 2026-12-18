import AppKit
import SwiftUI

struct SliderSourceAnimation: Equatable, Sendable {
    let assetID: PhotoAssetID?
    let isEnabled: Bool
    var isAwaitingDocument = false
}

/// A cubic Hermite segment lets a changing bound value retarget an in-flight presentation without
/// resetting its position or velocity. The view can keep one frame loop alive while SwiftUI sends
/// newer targets during a source change.
struct SliderValueAnimation: Equatable, Sendable {
    private(set) var startValue: Double
    private(set) var targetValue: Double
    private(set) var startTime: Double
    private(set) var duration: Double
    private(set) var startVelocity: Double

    init(from startValue: Double, to targetValue: Double, at startTime: Double, duration: Double) {
        self.startValue = startValue
        self.targetValue = targetValue
        self.startTime = startTime
        self.duration = duration
        self.startVelocity = 0
    }

    func value(at time: Double) -> Double {
        let progress = min(max((time - startTime) / duration, 0), 1)
        let progressSquared = progress * progress
        let progressCubed = progressSquared * progress
        let startWeight = 2 * progressCubed - 3 * progressSquared + 1
        let velocityWeight = progressCubed - 2 * progressSquared + progress
        let targetWeight = -2 * progressCubed + 3 * progressSquared
        return startWeight * startValue
            + velocityWeight * duration * startVelocity
            + targetWeight * targetValue
    }

    func velocity(at time: Double) -> Double {
        let progress = min(max((time - startTime) / duration, 0), 1)
        let progressSquared = progress * progress
        let startWeight = 6 * progressSquared - 6 * progress
        let velocityWeight = 3 * progressSquared - 4 * progress + 1
        let targetWeight = -6 * progressSquared + 6 * progress
        return (startWeight * startValue + targetWeight * targetValue) / duration
            + velocityWeight * startVelocity
    }

    mutating func retarget(to target: Double, at time: Double, duration: Double) {
        let currentValue = value(at: time)
        let currentVelocity = velocity(at: time)
        startValue = currentValue
        targetValue = target
        startTime = time
        self.duration = duration
        startVelocity = currentVelocity
    }
}

private struct SliderSourceAnimationKey: EnvironmentKey {
    static let defaultValue = SliderSourceAnimation(assetID: nil, isEnabled: false)
}

extension EnvironmentValues {
    var sliderSourceAnimation: SliderSourceAnimation {
        get { self[SliderSourceAnimationKey.self] }
        set { self[SliderSourceAnimationKey.self] = newValue }
    }
}

/// A slider whose filled track starts at the control's neutral value rather than at the left edge.
///
/// `SwiftUI.Slider` on macOS always fills from the minimum, so a bipolar control sitting on its
/// neutral — Exposure 0 in −5…5, Contrast 0 in −100…100 — draws as half-adjusted while applying
/// nothing. There is no public `SliderStyle` to correct that with, and faking it by overlaying a
/// SwiftUI shape on a stock `Slider` means guessing at the knob inset and bar height. So this wraps
/// `NSSlider` and overrides the single cell method that draws the bar, where the geometry is
/// available rather than assumed (`knobRect(flipped:)`).
///
/// **Only the bar and knob drawing are ours.** Hit-testing and drag tracking, arrow- and page-key
/// handling, and the native slider accessibility element all stay AppKit's, which is what keeps the
/// interaction identical to the `Slider` this replaces.
///
/// Unipolar controls — a brush size, a Look intensity, a mask amount — pass `neutral:
/// range.lowerBound` and get the familiar left-origin fill out of the same code path. See
/// `SliderFill.span(value:neutral:in:)`.
struct NeutralOriginSlider: NSViewRepresentable {
    @Binding private var value: Double
    private let range: ClosedRange<Double>
    private let step: Double?
    private let neutral: Double
    private let trackStyle: SliderTrackStyle
    private let accessibilityTitle: String?
    private let accessibilityReadout: String?
    private let onEditingChanged: (Bool) -> Void
    private let onReset: (() -> Void)?

    /// - Parameters:
    ///   - neutral: The value at which this control does nothing, **in slider space** — the same
    ///     space `value` and `range` are in. Pass `range.lowerBound` for a unipolar control.
    ///   - onReset: Invoked once when the user double-clicks the thumb. Pass the same action the
    ///     row's label and accessibility reset use so undo, grouping and image-specific defaults
    ///     stay in one place. `nil` leaves the thumb without a reset gesture.
    ///   - accessibilityTitle: Mirrored onto the `NSSlider` itself, alongside whatever
    ///     `.accessibilityLabel` the caller applies to this view. Belt and braces: a representable's
    ///     SwiftUI accessibility modifiers and the wrapped view's own attributes are two different
    ///     places to set the same thing, and which one VoiceOver reads is not ours to decide.
    init(
        value: Binding<Double>,
        in range: ClosedRange<Double>,
        neutral: Double,
        step: Double? = nil,
        trackStyle: SliderTrackStyle = .neutral,
        accessibilityTitle: String? = nil,
        accessibilityReadout: String? = nil,
        onEditingChanged: @escaping (Bool) -> Void = { _ in },
        onReset: (() -> Void)? = nil
    ) {
        self._value = value
        self.range = range
        self.step = step
        self.neutral = neutral
        self.trackStyle = trackStyle
        self.accessibilityTitle = accessibilityTitle
        self.accessibilityReadout = accessibilityReadout
        self.onEditingChanged = onEditingChanged
        self.onReset = onReset
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            value: $value, step: step, onEditingChanged: onEditingChanged, onReset: onReset
        )
    }

    func makeNSView(context: Context) -> NSSlider {
        let slider = NSSlider()
        let cell = NeutralOriginSliderCell()
        cell.sliderType = .linear
        cell.controlSize = .regular
        slider.cell = cell
        slider.isContinuous = true
        slider.target = context.coordinator
        slider.action = #selector(Coordinator.sliderMoved(_:))
        // NSSlider has no intrinsic width; without this it can win layout arguments against the
        // label and readout sharing its row.
        slider.setContentHuggingPriority(.defaultLow, for: .horizontal)
        slider.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        cell.trackingDidChange = { [weak coordinator = context.coordinator] isTracking in
            coordinator?.trackingChanged(isTracking)
        }
        cell.thumbDoubleClicked = { [weak coordinator = context.coordinator] slider in
            coordinator?.performReset(on: slider)
        }
        _ = context.coordinator.updateAnimationAssetID(
            context.environment.sliderSourceAnimation.assetID,
            isAwaitingDocument: context.environment.sliderSourceAnimation.isAwaitingDocument
        )
        cell.hasThumbReset = onReset != nil
        apply(to: slider, coordinator: context.coordinator, animated: false)
        return slider
    }

    func updateNSView(_ slider: NSSlider, context: Context) {
        context.coordinator.value = $value
        context.coordinator.step = step
        context.coordinator.onEditingChanged = onEditingChanged
        context.coordinator.onReset = onReset
        (slider.cell as? NeutralOriginSliderCell)?.hasThumbReset = onReset != nil
        _ = context.coordinator.updateAnimationAssetID(
            context.environment.sliderSourceAnimation.assetID,
            isAwaitingDocument: context.environment.sliderSourceAnimation.isAwaitingDocument
        )
        apply(
            to: slider,
            coordinator: context.coordinator,
            animated: (context.coordinator.isSourceAnimationActive
                && context.environment.sliderSourceAnimation.isEnabled)
                || (context.transaction.animation != nil && !context.transaction.disablesAnimations)
        )
    }

    private func apply(to slider: NSSlider, coordinator: Coordinator, animated: Bool) {
        slider.minValue = range.lowerBound
        slider.maxValue = max(range.upperBound, range.lowerBound)
        (slider.cell as? NeutralOriginSliderCell)?.neutral = neutral
        (slider.cell as? NeutralOriginSliderCell)?.trackStyle = trackStyle

        // Never fight the drag: while the knob is being tracked the slider is the source of truth,
        // and the binding behind it is debounced, so writing back mid-gesture would stutter.
        if !coordinator.isTracking, slider.doubleValue != value {
            coordinator.present(
                value, on: slider, animated: animated,
                holdTarget: coordinator.isAwaitingSourceDocument
            )
        }

        if let accessibilityTitle { slider.setAccessibilityLabel(accessibilityTitle) }
        if let accessibilityReadout, !coordinator.isAwaitingSourceDocument {
            coordinator.cacheAccessibilityReadout(accessibilityReadout)
        }
        if let readout = coordinator.accessibilityReadout {
            slider.setAccessibilityValueDescription(readout)
        }
        slider.needsDisplay = true
    }

    @MainActor
    final class Coordinator: NSObject {
        var value: Binding<Double>
        var step: Double?
        var onEditingChanged: (Bool) -> Void
        var onReset: (() -> Void)?
        private(set) var isTracking = false
        private var valueAnimation: Task<Void, Never>?
        private var valueAnimationTarget: Double?
        private var valueAnimationState: SliderValueAnimation?
        private var animationAssetID: PhotoAssetID?
        private var sourceAnimationDeadline = 0.0
        private(set) var isAwaitingSourceDocument = false
        private var lastAccessibilityReadout: String?

        var isSourceAnimationActive: Bool {
            ProcessInfo.processInfo.systemUptime < sourceAnimationDeadline
        }

        func updateAnimationAssetID(
            _ assetID: PhotoAssetID?, isAwaitingDocument: Bool
        ) -> Bool {
            let changed = animationAssetID != nil && animationAssetID != assetID
            if changed {
                // The document and AppKit representables can update in separate SwiftUI passes.
                // Keep the source-switch animation window open long enough to catch both.
                sourceAnimationDeadline = ProcessInfo.processInfo.systemUptime + 1.2
            }
            animationAssetID = assetID
            isAwaitingSourceDocument = isAwaitingDocument
            return changed
        }

        var accessibilityReadout: String? { lastAccessibilityReadout }

        func cacheAccessibilityReadout(_ readout: String) {
            lastAccessibilityReadout = readout
        }

        init(
            value: Binding<Double>,
            step: Double?,
            onEditingChanged: @escaping (Bool) -> Void,
            onReset: (() -> Void)? = nil
        ) {
            self.value = value
            self.step = step
            self.onEditingChanged = onEditingChanged
            self.onReset = onReset
        }

        /// Runs the caller's reset and synchronizes the cell before AppKit sends its trailing
        /// action for the consumed mouse sequence.
        func performReset(on slider: NSSlider) {
            cancelValueAnimation()
            onReset?()
            slider.doubleValue = value.wrappedValue
        }

        @objc func sliderMoved(_ sender: NSSlider) {
            // Keyboard and accessibility actions do not enter AppKit's pointer-tracking path.
            // Stop a source-change animation before accepting either as the new source of truth.
            cancelValueAnimation()
            let snapped = Self.snapped(
                sender.doubleValue,
                step: step,
                in: sender.minValue...sender.maxValue
            )
            if sender.doubleValue != snapped { sender.doubleValue = snapped }
            // The stamp scopes the action's time to this binding write, so the preview path can
            // measure from the control rather than from coordinator admission.
            LiveEditControlAction.performing(value: snapped, previousValue: value.wrappedValue) {
                value.wrappedValue = snapped
            }
        }

        func present(
            _ target: Double, on slider: NSSlider, animated: Bool, holdTarget: Bool = false
        ) {
            guard !holdTarget else { return }
            guard animated else {
                cancelValueAnimation()
                slider.doubleValue = target
                slider.needsDisplay = true
                return
            }

            if var animation = valueAnimationState {
                guard valueAnimationTarget != target else { return }
                animation.retarget(
                    to: target,
                    at: ProcessInfo.processInfo.systemUptime,
                    duration: Self.valueAnimationDuration
                )
                valueAnimationState = animation
                valueAnimationTarget = target
                return
            }

            let start = slider.doubleValue
            let startTime = ProcessInfo.processInfo.systemUptime
            let duration = Self.valueAnimationDuration
            valueAnimationState = SliderValueAnimation(
                from: start, to: target, at: startTime, duration: duration
            )
            valueAnimationTarget = target
            valueAnimation = Task { @MainActor [weak self, weak slider] in
                while !Task.isCancelled {
                    guard let self, let slider, let animation = self.valueAnimationState else {
                        return
                    }
                    let now = ProcessInfo.processInfo.systemUptime
                    slider.doubleValue = animation.value(at: now)
                    slider.needsDisplay = true
                    guard now < animation.startTime + animation.duration else { break }
                    do {
                        try await Task.sleep(for: .milliseconds(16))
                    } catch {
                        return
                    }
                }
                guard !Task.isCancelled, let self, let slider,
                      let animation = self.valueAnimationState
                else { return }
                slider.doubleValue = animation.targetValue
                slider.needsDisplay = true
                self.valueAnimation = nil
                self.valueAnimationTarget = nil
                self.valueAnimationState = nil
            }
        }

        private static let valueAnimationDuration = 0.38

        private func cancelValueAnimation() {
            valueAnimation?.cancel()
            valueAnimation = nil
            valueAnimationTarget = nil
            valueAnimationState = nil
        }

        private static func snapped(
            _ value: Double,
            step: Double?,
            in range: ClosedRange<Double>
        ) -> Double {
            guard let step, step.isFinite, step > 0 else { return value }
            let offset = ((value - range.lowerBound) / step).rounded() * step
            return min(max(range.lowerBound + offset, range.lowerBound), range.upperBound)
        }

        /// Balanced, because `onEditingChanged(false)` ends a preview interaction: an unpaired end
        /// would drop the preview back to settled quality mid-drag.
        func trackingChanged(_ tracking: Bool) {
            guard tracking != isTracking else { return }
            isTracking = tracking
            if tracking {
                cancelValueAnimation()
            }
            onEditingChanged(tracking)
        }
    }
}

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

    fileprivate var usesGradient: Bool { self != .neutral }

    fileprivate func gradient(neutralFraction: CGFloat) -> NSGradient? {
        func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> NSColor {
            NSColor(calibratedRed: red, green: green, blue: blue, alpha: 1)
        }
        func hueColor(_ hue: Double, saturation: CGFloat, brightness: CGFloat) -> NSColor {
            let wrapped = hue - floor(hue)
            return NSColor(
                calibratedHue: CGFloat(wrapped),
                saturation: saturation,
                brightness: brightness,
                alpha: 1
            )
        }
        let neutral = min(max(neutralFraction, 0), 1)
        func threePart(_ lower: NSColor, _ middle: NSColor, _ upper: NSColor) -> NSGradient {
            if neutral <= 0 {
                return NSGradient(colors: [middle, upper], atLocations: [0, 1], colorSpace: .deviceRGB)!
            }
            if neutral >= 1 {
                return NSGradient(colors: [lower, middle], atLocations: [0, 1], colorSpace: .deviceRGB)!
            }
            return NSGradient(
                colors: [lower, middle, upper], atLocations: [0, neutral, 1], colorSpace: .deviceRGB
            )!
        }
        func intensity(_ reduced: NSColor, _ middle: NSColor, _ vividFirst: NSColor, _ vividLast: NSColor) -> NSGradient {
            if neutral <= 0 {
                return NSGradient(colors: [middle, vividFirst, vividLast], atLocations: [0, 0.55, 1], colorSpace: .deviceRGB)!
            }
            if neutral >= 1 {
                return NSGradient(colors: [reduced, middle], atLocations: [0, 1], colorSpace: .deviceRGB)!
            }
            let vividStart = neutral + (1 - neutral) * 0.55
            return NSGradient(
                colors: [reduced, middle, vividFirst, vividLast],
                atLocations: [0, neutral, vividStart, 1], colorSpace: .deviceRGB
            )!
        }
        switch self {
        case .neutral:
            return nil
        case .temperature:
            return threePart(
                color(0.08, 0.38, 0.88), color(0.56, 0.65, 0.74), color(1.00, 0.50, 0.08)
            )
        case .tint:
            return threePart(
                color(0.10, 0.72, 0.30), color(0.62, 0.68, 0.64), color(0.94, 0.16, 0.62)
            )
        case .saturation:
            return intensity(
                color(0.28, 0.34, 0.40), color(0.55, 0.62, 0.66),
                color(0.00, 0.84, 0.66), color(0.96, 0.38, 0.16)
            )
        case .vibrance:
            return intensity(
                color(0.30, 0.32, 0.40), color(0.55, 0.60, 0.68),
                color(0.06, 0.62, 0.98), color(0.90, 0.14, 0.76)
            )
        case .hue:
            return NSGradient(
                colors: [.systemRed, .systemYellow, .systemGreen, .systemCyan, .systemBlue, .systemPurple, .systemRed],
                atLocations: [0, 1.0 / 6, 2.0 / 6, 3.0 / 6, 4.0 / 6, 5.0 / 6, 1], colorSpace: .deviceRGB
            )
        case .localizedHue(let center, let halfSpan):
            let span = max(halfSpan, 0.001)
            let stops: [(Double, CGFloat)] = [
                (center - span, 0),
                (center - span * 0.5, 0.25),
                (center, 0.5),
                (center + span * 0.5, 0.75),
                (center + span, 1),
            ]
            let colors = stops.map { hueColor($0.0, saturation: 0.9, brightness: 0.92) }
            let locations = stops.map(\.1)
            return NSGradient(colors: colors, atLocations: locations, colorSpace: .deviceRGB)
        case .channelSaturation(let hue):
            return threePart(
                color(0.40, 0.40, 0.42),
                hueColor(hue, saturation: 0.38, brightness: 0.78),
                hueColor(hue, saturation: 0.95, brightness: 0.92)
            )
        }
    }
}

/// The one piece of `NeutralOriginSlider` that draws.
///
/// `drawKnob` replaces the stock capsule with a flat disc in the suite's primary accent, the same
/// copper as the tone curve. The cell's knob geometry, hit testing, and tracking remain AppKit's,
/// so the control still behaves like a macOS slider. The disc is inset from the native knob rect,
/// which keeps the coloured bar from looking capped by a wide system thumb.
final class NeutralOriginSliderCell: NSSliderCell {
    /// The drawn disc is 60% of AppKit's native knob. The native rect remains the source of
    /// travel geometry and hit testing, so the smaller visual does not make the control harder
    /// to grab or change where values reach the track ends.
    static let knobVisualScale: CGFloat = 0.6

    /// The value the fill is anchored at, in slider space.
    var neutral: Double = 0
    /// The visual explanation of this slider's effect. `.neutral` retains the ordinary adaptive
    /// AppKit treatment for controls where colour would imply a result we cannot honestly show.
    var trackStyle: SliderTrackStyle = .neutral

    /// Called with `true` when a drag starts and `false` when it ends. `NSCell`'s tracking pipeline
    /// rather than the action message, because the action also fires for keyboard changes, which
    /// are not a drag and must not open a preview interaction that nothing closes.
    var trackingDidChange: (@MainActor (Bool) -> Void)?

    /// Called for the second press of a double-click that began and ended on the thumb.
    var thumbDoubleClicked: (@MainActor (NSSlider) -> Void)?
    /// Whether a thumb double-click has anything to do. Without a reset the gesture is inert and
    /// the press tracks like any other.
    var hasThumbReset = false
    private var previousPressWasOnThumb = false

    /// Decides whether a press is the reset gesture. Both presses must land on the thumb: a
    /// double-click on the track moves the thumb under the pointer with its first press, so the
    /// second press would otherwise look like a thumb hit.
    static func isThumbReset(
        clickCount: Int, pressOnThumb: Bool, previousPressOnThumb: Bool
    ) -> Bool {
        clickCount == 2 && pressOnThumb && previousPressOnThumb
    }

    /// Returns `true` when the press was consumed as a reset and tracking must not begin.
    func consumesPress(at point: NSPoint, in controlView: NSView, clickCount: Int) -> Bool {
        let onThumb = knobRect(flipped: controlView.isFlipped).contains(point)
        let isReset = hasThumbReset
            && Self.isThumbReset(
                clickCount: clickCount, pressOnThumb: onThumb,
                previousPressOnThumb: previousPressWasOnThumb
            )
        // A consumed press resets the chain so a triple-click cannot reset twice.
        previousPressWasOnThumb = onThumb && !isReset
        if isReset, let slider = controlView as? NSSlider { thumbDoubleClicked?(slider) }
        return isReset
    }

    /// The drawn bar's thickness. `drawBar(inside:)` is handed a rect taller than the groove for a
    /// regular-size slider; the system bar is a 4pt centred stripe, so ours is too.
    private static let barThickness: CGFloat = 4

    /// How many times AppKit has asked this cell to draw its bar.
    ///
    /// Only `NeutralOriginSliderTests` reads it, and it earns its keep: the whole control rests on
    /// this method still being the one a linear slider's bar goes through, and if a future SDK
    /// stopped calling it every slider would quietly revert to a left-origin fill with no other
    /// symptom.
    private(set) var barDrawCount = 0

    override func drawBar(inside rect: NSRect, flipped: Bool) {
        barDrawCount += 1
        // AppKit's draw input is not the same geometry as its public barRect on every control
        // size. Use the native bar's centre as the vertical reference so our replacement track
        // and the knob below agree even when AppKit applies a size-specific offset.
        let fullBar = Self.barRect(in: rect, alignedTo: barRect(flipped: flipped))
        let radius = fullBar.height / 2
        guard minValue < maxValue else { return }

        // Measure the travel from the knob rather than assuming an inset: the knob centre sits at
        // the bar's left edge plus half a knob at the minimum, and half a knob short of the right
        // edge at the maximum.
        let nativeKnob = knobRect(flipped: flipped)
        let knobWidth = nativeKnob.width
        let travel = max(fullBar.width - knobWidth, 0)
        let origin = fullBar.minX + knobWidth / 2
        // The drawn disc is smaller than the native knob, so the full bar would protrude past it
        // at both ends. The visible track ends where the disc does at the extremes; travel and
        // hit testing keep using the native geometry.
        let bar = Self.visualTrack(in: fullBar, nativeKnob: nativeKnob)
        let range = minValue...maxValue
        let neutralFraction = CGFloat((neutral - minValue) / (maxValue - minValue))
        // The visual track belongs to the full bar. Only the value-to-position calculation uses
        // knob travel; using that inset rect for the gradient creates a grey half-thumb cap at both
        // ends even though the slider's bar itself reaches those edges.
        drawTrack(in: bar, radius: radius, neutralFraction: neutralFraction)

        let fill = SliderFill.span(value: doubleValue, neutral: neutral, in: range)
        guard !fill.isEmpty else {
            drawNeutralMarker(in: bar, at: origin + travel * neutralFraction)
            return
        }
        let fillRect = NSRect(
            x: origin + travel * fill.start,
            y: bar.minY,
            width: travel * (fill.end - fill.start),
            height: bar.height
        )
        drawActiveFill(in: fillRect, across: bar, radius: radius, neutralFraction: neutralFraction)
        drawNeutralMarker(in: bar, at: origin + travel * neutralFraction)
    }

    override func drawKnob(_ knobRect: NSRect) {
        // The native knob rect retains AppKit's horizontal travel and hit target, but its vertical
        // placement is not the visual alignment contract of the custom track on every SDK/control
        // size. Align only the drawn circle to AppKit's bar centre.
        let flipped = controlView?.isFlipped ?? false
        let circle = Self.circularKnobRect(
            in: knobRect,
            centeredOn: barRect(flipped: flipped).midY
        )
        guard !circle.isEmpty else { return }

        Self.drawThumb(in: circle, enabled: isEnabled)
    }

    /// A flat disc in `KromoraTheme.primaryAccent`. Disabled controls cool to a neutral grey.
    /// The edge is a darker shade of the same accent so the disc stays visible without becoming
    /// a second colour.
    static func drawThumb(in circle: NSRect, enabled: Bool) {
        let diameter = min(circle.width, circle.height)
        guard diameter > 0 else { return }

        let path = NSBezierPath(ovalIn: circle)
        let accent = KromoraTheme.primaryAccentNSColor
        let fill = enabled
            ? accent
            : NSColor(srgbRed: 0.58, green: 0.56, blue: 0.53, alpha: 1)
        let rim = enabled
            ? (accent.blended(withFraction: 0.45, of: .black) ?? accent)
            : NSColor(srgbRed: 0.40, green: 0.38, blue: 0.36, alpha: 1)
        fill.setFill()
        path.fill()
        rim.setStroke()
        path.lineWidth = max(0.75, diameter * 0.045)
        path.stroke()
    }

    override func startTracking(at startPoint: NSPoint, in controlView: NSView) -> Bool {
        let clickCount = NSApp.currentEvent?.clickCount ?? 1
        if consumesPress(at: startPoint, in: controlView, clickCount: clickCount) { return false }
        let started = super.startTracking(at: startPoint, in: controlView)
        if started { trackingDidChange?(true) }
        return started
    }

    override func stopTracking(
        last lastPoint: NSPoint, current stopPoint: NSPoint, in controlView: NSView,
        mouseIsUp flag: Bool
    ) {
        super.stopTracking(
            last: lastPoint, current: stopPoint, in: controlView, mouseIsUp: flag
        )
        trackingDidChange?(false)
    }

    private var fillColor: NSColor {
        isEnabled ? KromoraTheme.primaryAccentNSColor : .tertiaryLabelColor
    }

    private var emptyTrackColor: NSColor {
        isEnabled ? .tertiaryLabelColor : .quaternaryLabelColor
    }

    private func drawTrack(in bar: NSRect, radius: CGFloat, neutralFraction: CGFloat) {
        let barPath = NSBezierPath(roundedRect: bar, xRadius: radius, yRadius: radius)
        emptyTrackColor.setFill()
        barPath.fill()
        guard isEnabled,
            trackStyle.usesGradient,
            let gradient = trackStyle.gradient(neutralFraction: neutralFraction)
        else { return }

        NSGraphicsContext.saveGraphicsState()
        barPath.addClip()
        gradient.draw(
            from: NSPoint(x: bar.minX, y: bar.midY),
            to: NSPoint(x: bar.maxX, y: bar.midY), options: []
        )
        // The full range remains visible, while an active span gets the unmuted ramp below.
        emptyTrackColor.withAlphaComponent(0.22).setFill()
        NSBezierPath(rect: bar).fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawActiveFill(
        in fillRect: NSRect, across trackRect: NSRect, radius: CGFloat, neutralFraction: CGFloat
    ) {
        guard trackStyle.usesGradient,
            let gradient = trackStyle.gradient(neutralFraction: neutralFraction)
        else {
            fillColor.setFill()
            NSBezierPath(roundedRect: fillRect, xRadius: radius, yRadius: radius).fill()
            return
        }

        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(roundedRect: fillRect, xRadius: radius, yRadius: radius).addClip()
        // Draw from the bar endpoints, not the fill endpoints: the colour at a value has to be
        // the same whether the user reaches it from negative or positive territory.
        gradient.draw(
            from: NSPoint(x: trackRect.minX, y: trackRect.midY),
            to: NSPoint(x: trackRect.maxX, y: trackRect.midY), options: []
        )
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawNeutralMarker(in bar: NSRect, at position: CGFloat) {
        guard neutral > minValue, neutral < maxValue else { return }
        let marker = NSRect(x: position - 0.5, y: bar.minY - 1, width: 1, height: bar.height + 2)
        NSColor.labelColor.withAlphaComponent(isEnabled ? 0.72 : 0.35).setFill()
        NSBezierPath(roundedRect: marker, xRadius: 0.5, yRadius: 0.5).fill()
    }

    /// The bar trimmed horizontally to the extent of the drawn disc at the minimum and maximum.
    static func visualTrack(in bar: NSRect, nativeKnob: NSRect) -> NSRect {
        let diameter = min(nativeKnob.width, nativeKnob.height)
        let inset = max((nativeKnob.width - diameter * knobVisualScale) / 2, 0)
        guard bar.width > inset * 2 else { return bar }
        return bar.insetBy(dx: inset, dy: 0)
    }

    private static func barRect(in rect: NSRect, alignedTo nativeBar: NSRect) -> NSRect {
        guard rect.height > barThickness else { return rect }
        return NSRect(
            x: rect.minX, y: nativeBar.midY - barThickness / 2,
            width: rect.width, height: barThickness
        )
    }

    /// Fits a scaled circle inside AppKit's native knob rect. Its horizontal centre remains the
    /// native value position, while its vertical centre follows the visual bar rather than relying
    /// on an SDK-specific offset in the native knob rect.
    static func circularKnobRect(in rect: NSRect, centeredOn centerY: CGFloat? = nil) -> NSRect {
        let diameter = min(rect.width, rect.height)
        guard diameter > 0 else { return .zero }
        let visualDiameter = diameter * knobVisualScale
        return NSRect(
            x: rect.midX - visualDiameter / 2,
            y: (centerY ?? rect.midY) - visualDiameter / 2,
            width: visualDiameter,
            height: visualDiameter
        )
    }
}
