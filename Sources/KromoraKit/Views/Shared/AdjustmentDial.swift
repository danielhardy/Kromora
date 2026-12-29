import SwiftUI

/// A shared description of one editable value. The binding is tied to the photo that was active
/// when the description was made, so a late event from a removed dial cannot reach a new photo.
@MainActor
struct AdjustmentValue: Identifiable {
    let id: String
    let sourceKey: String
    let title: String
    /// What the value belongs to, such as the mixer color. The item row leaves it out.
    var subject: String?
    /// Follows the readout, such as a degree sign.
    var unit = ""
    let range: ClosedRange<Double>
    let neutral: Double
    /// The precision the control saves, matching what its readout shows.
    let step: Double
    let trackStyle: SliderTrackStyle
    /// How close to neutral, as a fraction of the scale, a drag snaps onto it. A control that needs
    /// small values near neutral, such as Straighten, narrows it.
    var snapRadius: CGFloat = AdjustmentDialMapping.defaultSnapRadius
    /// Set for a Kelvin control, whose scale is not linear.
    let temperatureScale: TemperatureSliderMapping?
    /// Gives the low end of the scale more room, for a size whose useful values are small.
    var isSquareRootScale = false
    /// False while the photo cannot supply the value yet, such as a RAW whose white balance is
    /// still being read.
    let isEnabled: Bool
    @Binding var value: Double
    let reset: () -> Void
    let beginInteraction: () -> Void
    let endInteraction: () -> Void
    /// Remembers the current value and returns the action that puts it back.
    let captureRestore: () -> () -> Void

    init(
        id: String, sourceKey: String = "", title: String, range: ClosedRange<Double>, neutral: Double,
        step: Double = 1, trackStyle: SliderTrackStyle = .neutral,
        temperatureScale: TemperatureSliderMapping? = nil, isEnabled: Bool = true,
        value: Binding<Double>, reset: @escaping () -> Void, beginInteraction: @escaping () -> Void,
        endInteraction: @escaping () -> Void, captureRestore: @escaping () -> () -> Void
    ) {
        self.id = id
        self.sourceKey = sourceKey
        self.title = title
        self.range = range
        self.neutral = neutral
        self.step = step
        self.trackStyle = trackStyle
        self.temperatureScale = temperatureScale
        self.isEnabled = isEnabled
        self._value = value
        self.reset = reset
        self.beginInteraction = beginInteraction
        self.endInteraction = endInteraction
        self.captureRestore = captureRestore
    }

    static func light(_ control: LightControl, in model: AppViewModel) -> Self {
        make(id: "light.\(control.rawValue)", title: control.title, range: control.range,
             neutral: control.neutral, step: control == .exposure ? 0.01 : 1, in: model,
             binding: { model.lightBinding(for: control) }, reset: { model.resetLight(control) },
             restore: { original, document in
                 control.setting(control.value(in: original.light), in: &document.light)
             })
    }

    static func color(_ control: ColorGlobalControl, in model: AppViewModel) -> Self {
        make(id: "color.\(control.rawValue)", title: control.title, range: control.range,
             neutral: control.neutral, trackStyle: control.trackStyle, in: model,
             binding: { model.colorBinding(for: control) }, reset: { model.resetColor(control) },
             restore: { original, document in
                 switch control {
                 case .vibrance: document.color.vibrance = original.color.vibrance
                 case .saturation: document.color.saturation = original.color.saturation
                 }
             })
    }

    /// Temperature or Tint. A RAW drives its decoder's neutral and starts from the as-shot value;
    /// other images drive the post-render node.
    static func whiteBalance(_ control: AdjustmentControl, in model: AppViewModel) -> Self {
        precondition(control == .temperature || control == .tint)
        let isRAW = model.sourceIsRAW
        let isTemperature = control == .temperature
        let range = !isRAW
            ? control.range
            : isTemperature ? DevelopControl.whiteBalance.range : DevelopControl.tintRange
        let neutral = !isRAW
            ? control.sliderMapped(control.neutral)
            : isTemperature ? model.developNeutral(for: .whiteBalance) : model.developTintNeutral
        return make(
            id: "color.\(control == .temperature ? "temperature" : "tint")",
            title: isTemperature ? "Temperature" : "Tint", range: range, neutral: neutral,
            trackStyle: isTemperature ? .temperature : .tint,
            temperatureScale: isTemperature ? TemperatureSliderMapping(kelvinRange: range) : nil,
            isEnabled: !isRAW || model.capabilities.rawCapabilities != nil, in: model,
            binding: { model.whiteBalanceBinding(for: control) },
            reset: { model.resetWhiteBalance(control) },
            restore: { original, document in
                if isRAW {
                    document.rawDevelop.neutralTemperature = original.rawDevelop.neutralTemperature
                    document.rawDevelop.neutralTint = original.rawDevelop.neutralTint
                } else {
                    document.adjustments = original.adjustments
                }
            })
    }

    static func effects(_ control: EffectsControl, in model: AppViewModel) -> Self {
        make(id: "effects.\(control.rawValue)", title: control.title, range: control.range,
             neutral: control.neutral, in: model,
             binding: { model.effectsBinding(for: control) }, reset: { model.resetEffects(control) },
             restore: { original, document in
                 document.effects = control.setting(
                     control.value(in: original.effects), in: document.effects)
             })
    }

    static func lightControls(in model: AppViewModel) -> [Self] {
        LightControl.allCases.map { light($0, in: model) }
    }

    static func colorControls(in model: AppViewModel) -> [Self] {
        [whiteBalance(.temperature, in: model), whiteBalance(.tint, in: model)]
            + ColorGlobalControl.allCases.map { color($0, in: model) }
    }

    static func effectsControls(in model: AppViewModel) -> [Self] {
        EffectsControl.allCases.map { effects($0, in: model) }
    }

    static func make(
        id: String, title: String, range: ClosedRange<Double>, neutral: Double,
        step: Double = 1, trackStyle: SliderTrackStyle = .neutral,
        temperatureScale: TemperatureSliderMapping? = nil, isEnabled: Bool = true,
        in model: AppViewModel,
        binding: () -> Binding<Double>, reset: @escaping () -> Void,
        restore: @escaping (EditDocument, inout EditDocument) -> Void
    ) -> Self {
        let source = model.activeAssetID
        let isCurrent = { source != nil && model.activeAssetID == source }
        let original = binding()
        let guarded = Binding(
            get: { original.wrappedValue },
            set: { newValue in
                guard isCurrent() else { return }
                original.wrappedValue = min(max(newValue, range.lowerBound), range.upperBound)
            }
        )
        return Self(
            id: id,
            sourceKey: source.map(String.init(describing:)) ?? "",
            title: title,
            range: range,
            neutral: neutral,
            step: step,
            trackStyle: trackStyle,
            temperatureScale: temperatureScale,
            isEnabled: isEnabled,
            value: guarded,
            reset: { guard isCurrent() else { return }; reset() },
            beginInteraction: { guard isCurrent() else { return }; model.beginPreviewInteraction() },
            endInteraction: { guard isCurrent() else { return }; model.endPreviewInteraction() },
            captureRestore: {
                let start = model.document
                return {
                    guard isCurrent() else { return }
                    model.restoreControlAfterCancelledDrag(from: start, copy: restore)
                }
            }
        )
    }

    var fullTitle: String { subject.map { "\($0) \(title)" } ?? title }

    /// Distinguishes one control on one photo. Views key their transient state on it.
    var identity: String { "\(sourceKey)/\(id)" }

    private var fractionDigits: Int { step >= 1 ? 0 : step >= 0.1 ? 1 : 2 }

    var entry: SliderValueEntry {
        SliderValueEntry(range: range, step: step, fractionDigits: fractionDigits)
    }

    var readout: String {
        let shown = entry.snapped(value)
        return (shown == 0 ? 0 : shown).formatted(
            .number.precision(.fractionLength(fractionDigits)).grouping(.never)
                .sign(strategy: range.lowerBound < 0 ? .always(includingZero: false) : .automatic))
            + unit
    }

    var isChanged: Bool { abs(value - neutral) > 1e-9 }

    /// Reset for a gesture that can land on a neutral control, where it must record nothing.
    func resetIfChanged() {
        if isChanged { reset() }
    }
    var valueBinding: Binding<Double> { $value }

    /// The value under `x` on a scale `width` wide, snapping to neutral.
    func value(atPosition x: CGFloat, width: CGFloat) -> Double {
        if isSquareRootScale {
            let neutralPosition = squareRootPosition(of: neutral)
            let position = AdjustmentDialMapping.value(
                atPosition: x, width: width, in: 0...1, neutral: neutralPosition,
                snapRadius: snapRadius)
            return position == neutralPosition ? neutral : squareRootValue(at: position)
        }
        guard let temperatureScale else {
            return AdjustmentDialMapping.value(
                atPosition: x, width: width, in: range, neutral: neutral, snapRadius: snapRadius)
        }
        let neutralPosition = temperatureScale.sliderPosition(for: neutral)
        let position = AdjustmentDialMapping.value(
            atPosition: x, width: width, in: TemperatureSliderMapping.sliderRange,
            neutral: neutralPosition)
        return position == neutralPosition ? neutral : temperatureScale.kelvinValue(for: position)
    }

    /// Where the marker for `value` is drawn on a scale `width` wide.
    func markerPosition(of value: Double, width: CGFloat) -> CGFloat {
        if isSquareRootScale {
            return AdjustmentDialMapping.position(
                of: squareRootPosition(of: value), width: width, in: 0...1)
        }
        guard let temperatureScale else {
            return AdjustmentDialMapping.position(of: value, width: width, in: range)
        }
        return AdjustmentDialMapping.position(
            of: temperatureScale.sliderPosition(for: value), width: width,
            in: TemperatureSliderMapping.sliderRange)
    }

    /// The value after dragging `translation` points away from `start` on a scale `width` wide.
    /// Travelling the scale covers the whole range; right raises the value.
    func value(draggedBy translation: CGFloat, from start: Double, width: CGFloat) -> Double {
        value(atPosition: markerPosition(of: start, width: width) + translation, width: width)
    }

    private func squareRootPosition(of value: Double) -> Double {
        let fraction = (value - range.lowerBound) / (range.upperBound - range.lowerBound)
        return max(0, min(1, fraction)).squareRoot()
    }

    private func squareRootValue(at position: Double) -> Double {
        range.lowerBound + position * position * (range.upperBound - range.lowerBound)
    }

    /// One VoiceOver adjust action: one hundredth of the range and one undo step. A step that would
    /// pass neutral stops on it.
    func adjust(increment: Bool) {
        let start = value
        var next: Double
        if let temperatureScale {
            let position = temperatureScale.sliderPosition(for: start) + (increment ? 0.01 : -0.01)
            next = entry.snapped(temperatureScale.kelvinValue(for: position))
        } else {
            let amount = max((range.upperBound - range.lowerBound) / 100, step)
            next = entry.snapped(start + (increment ? amount : -amount))
        }
        if (start - neutral) * (next - neutral) < 0 { next = neutral }
        beginInteraction()
        value = next
        endInteraction()
    }
}

/// One drag on one control: one undo step, however many movements it makes. It keeps the control
/// it started on, so later movement can never retarget another control or photo.
@MainActor
struct AdjustmentDrag {
    private var held: (control: AdjustmentValue, start: Double, restore: () -> Void)?

    var isActive: Bool { held != nil }

    /// Returns `true` when this movement brings the value onto neutral.
    @discardableResult
    mutating func move(_ control: AdjustmentValue, to proposed: Double) -> Bool {
        beginIfNeeded(control)
        guard let held, held.control.identity == control.identity else { return false }
        // A RAW's as-shot neutral is not a whole number, so snapping must not move off it.
        let next = proposed == held.control.neutral
            ? proposed : held.control.entry.snapped(proposed)
        let reachesNeutral = next == held.control.neutral && held.control.value != next
        held.control.value = next
        return reachesNeutral
    }

    /// Moves relative to the value the drag started on, so where the finger lands changes nothing.
    /// Returns `true` when this movement brings the value onto neutral.
    @discardableResult
    mutating func move(_ control: AdjustmentValue, by translation: CGFloat, width: CGFloat) -> Bool {
        beginIfNeeded(control)
        guard let held else { return false }
        return move(
            control,
            to: held.control.value(draggedBy: translation, from: held.start, width: width))
    }

    private mutating func beginIfNeeded(_ control: AdjustmentValue) {
        guard held == nil else { return }
        held = (control, control.value, control.captureRestore())
        control.beginInteraction()
    }

    mutating func end() {
        held?.control.endInteraction()
        held = nil
    }

    /// Restores the starting value, for a drag the system cancelled or a dial removed mid-drag.
    mutating func cancel() {
        held?.restore()
        end()
    }
}

/// Converts between a horizontal position and the fixed range shown by the dial.
enum AdjustmentDialMapping {
    /// Space left at each end of the scale so the marker is never clipped.
    static let inset: CGFloat = 7
    static let defaultSnapRadius: CGFloat = 0.018

    static func value(
        at x: CGFloat, width: CGFloat, in range: ClosedRange<Double>, neutral: Double,
        snapRadius: CGFloat = defaultSnapRadius
    ) -> Double {
        guard width > 0 else { return neutral }
        let fraction = min(max(x / width, 0), 1)
        let neutralFraction = (neutral - range.lowerBound) / (range.upperBound - range.lowerBound)
        if abs(fraction - neutralFraction) <= snapRadius { return neutral }
        return range.lowerBound + Double(fraction) * (range.upperBound - range.lowerBound)
    }

    /// Where the marker for `value` is drawn in a scale `width` wide, including both insets.
    static func position(of value: Double, width: CGFloat, in range: ClosedRange<Double>) -> CGFloat {
        let fraction = (value - range.lowerBound) / (range.upperBound - range.lowerBound)
        return inset + CGFloat(fraction) * max(width - 2 * inset, 0)
    }

    /// The inverse of `position`, so the marker stays under the finger.
    static func value(
        atPosition x: CGFloat, width: CGFloat, in range: ClosedRange<Double>, neutral: Double,
        snapRadius: CGFloat = defaultSnapRadius
    ) -> Double {
        value(
            at: x - inset, width: width - 2 * inset, in: range, neutral: neutral,
            snapRadius: snapRadius)
    }
}

/// Fixed-range adjustment control. Touch density draws the scrolling scale used on iPhone and iPad;
/// compact density is the 40 pt slider row for the Mac.
struct AdjustmentDial: View {
    enum Density { case touch, compact }

    let control: AdjustmentValue
    var density: Density = .touch

    var body: some View {
        VStack(spacing: density == .touch ? 4 : 2) {
            AdjustmentReadout(control: control, density: density)
            switch density {
            case .touch: AdjustmentScale(control: control)
            case .compact: compactSlider
            }
        }
        // A photo or control change discards the drag and any typed text with the old views.
        .id(control.identity)
        .frame(minHeight: density == .touch ? nil : 40)
        .accessibilityElement(children: .contain)
    }

    private var compactSlider: some View {
        NeutralOriginSlider(
            value: control.valueBinding, in: control.range, neutral: control.neutral,
            step: control.step, trackStyle: control.trackStyle,
            accessibilityTitle: control.fullTitle, accessibilityReadout: control.readout,
            onEditingChanged: { editing in
                if editing { control.beginInteraction() } else { control.endInteraction() }
            },
            onReset: control.reset
        )
        .accessibilityLabel(control.fullTitle)
        .accessibilityValue(control.readout)
    }
}

/// The touch scale: the ticks scroll under a marker fixed at the center. It owns the drag, so it must be keyed on `AdjustmentValue.identity`.
struct AdjustmentScale: View {
    let control: AdjustmentValue
    @State private var drag = AdjustmentDrag()
    @State private var neutralSnaps = 0
    // Gesture state also resets when the system cancels a drag, which reports no end.
    @GestureState private var isDragActive = false

    private static let height: CGFloat = 52

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack {
                scale(width: width)
                    // Puts the current value under the center marker.
                    .offset(x: width / 2 - control.markerPosition(of: control.value, width: width))
                RoundedRectangle(cornerRadius: 2)
                    .fill(KromoraTheme.primaryAccent)
                    .frame(width: 4, height: 40)
            }
            .frame(width: width, height: Self.height)
            .clipped()
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 6)
                    .updating($isDragActive) { _, active, _ in active = true }
                    .onChanged { gesture in
                        if drag.move(control, by: gesture.translation.width, width: width) {
                            neutralSnaps += 1
                        }
                    }
                    .onEnded { _ in drag.end() }
            )
            .onTapGesture(count: 2, perform: control.reset)
            // The shapes are not accessibility elements themselves, so the dial declares one.
            .accessibilityElement()
            .accessibilityLabel(control.fullTitle)
            .accessibilityValue(control.readout)
            .accessibilityHint("Swipe up or down to adjust.")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: control.adjust(increment: true)
                case .decrement: control.adjust(increment: false)
                @unknown default: break
                }
            }
            .accessibilityAction(named: Text("Reset to neutral"), control.reset)
        }
        .frame(height: Self.height)
        // A finished drag has already ended in `onEnded`.
        .onChange(of: isDragActive) { _, active in
            if !active { drag.cancel() }
        }
        .onDisappear { drag.cancel() }
        .sensoryFeedback(.impact(weight: .light), trigger: neutralSnaps)
    }

    /// The whole range laid out across `width`: ticks, the neutral mark and any gradient strip.
    private func scale(width: CGFloat) -> some View {
        let inset = AdjustmentDialMapping.inset
        let tickCount = max(Int((width - 2 * inset) / 8), 1) + 1
        return ZStack {
            HStack(spacing: 0) {
                ForEach(0..<tickCount, id: \.self) { tick in
                    Capsule().fill(Color.secondary.opacity(0.65))
                        .frame(width: 1, height: 20)
                    if tick != tickCount - 1 { Spacer(minLength: 0) }
                }
            }
            .padding(.horizontal, inset)
            Capsule().fill(Color.primary)
                .frame(width: 2, height: 28)
                .position(
                    x: control.markerPosition(of: control.neutral, width: width),
                    y: Self.height / 2)
        }
        .frame(width: width, height: Self.height)
        .overlay(alignment: .bottom) {
            if control.trackStyle != .neutral {
                let neutralFraction = control.temperatureScale?.sliderPosition(for: control.neutral)
                    ?? (control.neutral - control.range.lowerBound)
                    / (control.range.upperBound - control.range.lowerBound)
                LinearGradient(
                    stops: control.trackStyle.dialStops(neutralFraction: neutralFraction),
                    startPoint: .leading, endPoint: .trailing
                )
                .clipShape(Capsule())
                // Spans the ticks, so each color sits at the value it stands for.
                .frame(height: 5).padding(.horizontal, inset)
                .accessibilityHidden(true)
            }
        }
    }
}

/// Name, value and reset. Tapping the value types an exact one.
struct AdjustmentReadout: View {
    let control: AdjustmentValue
    var density: AdjustmentDial.Density = .touch
    @ScaledMetric(relativeTo: .title2) private var touchValueWidth: CGFloat = 80

    var body: some View {
        Group {
            switch density {
            case .touch: touchRow
            case .compact: compactRow
            }
        }
        .id(control.identity)
    }

    private var touchRow: some View {
        HStack(spacing: 8) {
            Group {
                if let subject = control.subject {
                    Text("\(Text(subject).font(.headline)) \(Text(control.title).font(.body).foregroundStyle(.secondary))")
                } else {
                    Text(control.title).font(.headline)
                }
            }
            .lineLimit(1)
            // A long name shrinks a little in the narrow panel rather than truncating.
            .minimumScaleFactor(0.75)
            .resetsAdjustment(control)
            valueField(
                width: touchValueWidth, font: .title2.weight(.semibold).monospacedDigit(),
                alignment: .leading, minHeight: 44)
            Spacer(minLength: 4)
            Button(action: control.reset) {
                Image(systemName: "arrow.counterclockwise")
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Reset \(control.fullTitle)")
        }
        .frame(minHeight: 44)
    }

    private var compactRow: some View {
        HStack(spacing: 6) {
            ResettableAdjustmentLabel(title: control.fullTitle, reset: control.reset)
            Spacer(minLength: 4)
            valueField(
                width: 68, font: .system(.caption, design: .monospaced),
                alignment: .trailing, minHeight: nil)
        }
    }

    private func valueField(
        width: CGFloat, font: Font, alignment: Alignment, minHeight: CGFloat?
    ) -> some View {
        SliderValueField(
            title: control.fullTitle, value: control.valueBinding, entry: control.entry,
            readout: control.readout, width: width, font: font,
            foreground: control.isChanged ? KromoraTheme.primaryAccent : nil,
            alignment: alignment, minHeight: minHeight,
            onEditingChanged: { editing in
                if editing { control.beginInteraction() } else { control.endInteraction() }
            }
        )
        .accessibilityIdentifier("editor-value-\(control.id)")
    }
}

struct AdjustmentItemRow<Leading: View, Trailing: View>: View {
    let controls: [AdjustmentValue]
    @Binding var selection: String
    var itemPadding: CGFloat = 14
    var spacing: CGFloat = 8
    /// Actions that belong to the row, before and after the values.
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: spacing) {
                leading
                ForEach(controls) { control in
                    let isSelected = selection == control.id
                    Button {
                        selection = control.id
                    } label: {
                        Text(control.title)
                            .font(.subheadline.weight(isSelected ? .semibold : .regular))
                            .foregroundStyle(
                                isSelected
                                    ? Color.primary
                                    : control.isChanged ? KromoraTheme.primaryAccent : .secondary)
                            .padding(.horizontal, itemPadding)
                            .frame(minWidth: 44, minHeight: 44)
                            .background(isSelected ? Color.secondary.opacity(0.22) : .clear,
                                        in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                    // Colour alone does not reach VoiceOver.
                    .accessibilityValue(control.isChanged ? control.readout : "")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier("editor-control-\(control.id)")
                }
                trailing
            }
        }
        .scrollIndicators(.hidden)
        .frame(minHeight: 44)
    }
}

extension AdjustmentItemRow where Leading == EmptyView, Trailing == EmptyView {
    init(
        controls: [AdjustmentValue], selection: Binding<String>, itemPadding: CGFloat = 14,
        spacing: CGFloat = 8
    ) {
        self.init(controls: controls, selection: selection, itemPadding: itemPadding,
                  spacing: spacing, leading: { EmptyView() }, trailing: { EmptyView() })
    }
}

extension SliderTrackStyle {
    /// The ramps `NeutralOriginSlider` draws on the Mac, as SwiftUI stops.
    func dialStops(neutralFraction: Double) -> [Gradient.Stop] {
        func rgb(_ red: Double, _ green: Double, _ blue: Double) -> Color {
            Color(red: red, green: green, blue: blue)
        }
        func hue(_ hue: Double, _ saturation: Double, _ brightness: Double) -> Color {
            Color(hue: hue - floor(hue), saturation: saturation, brightness: brightness)
        }
        func stops(_ pairs: [(Color, Double)]) -> [Gradient.Stop] {
            pairs.map { Gradient.Stop(color: $0.0, location: $0.1) }
        }
        let neutral = min(max(neutralFraction, 0), 1)
        func threePart(_ lower: Color, _ middle: Color, _ upper: Color) -> [Gradient.Stop] {
            if neutral <= 0 { return stops([(middle, 0), (upper, 1)]) }
            if neutral >= 1 { return stops([(lower, 0), (middle, 1)]) }
            return stops([(lower, 0), (middle, neutral), (upper, 1)])
        }
        func intensity(
            _ reduced: Color, _ middle: Color, _ vividFirst: Color, _ vividLast: Color
        ) -> [Gradient.Stop] {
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
            return threePart(rgb(0.08, 0.38, 0.88), rgb(0.56, 0.65, 0.74), rgb(1.00, 0.50, 0.08))
        case .tint:
            return threePart(rgb(0.10, 0.72, 0.30), rgb(0.62, 0.68, 0.64), rgb(0.94, 0.16, 0.62))
        case .saturation:
            return intensity(
                rgb(0.28, 0.34, 0.40), rgb(0.55, 0.62, 0.66),
                rgb(0.00, 0.84, 0.66), rgb(0.96, 0.38, 0.16))
        case .vibrance:
            return intensity(
                rgb(0.30, 0.32, 0.40), rgb(0.55, 0.60, 0.68),
                rgb(0.06, 0.62, 0.98), rgb(0.90, 0.14, 0.76))
        case .hue:
            let wheel: [Color] = [.red, .yellow, .green, .cyan, .blue, .purple, .red]
            return stops(wheel.enumerated().map { ($0.element, Double($0.offset) / 6) })
        case .localizedHue(let center, let halfSpan):
            let span = max(halfSpan, 0.001)
            return stops([-1, -0.5, 0, 0.5, 1].map {
                (hue(center + span * $0, 0.9, 0.92), ($0 + 1) / 2)
            })
        case .channelSaturation(let channel):
            return threePart(
                rgb(0.40, 0.40, 0.42), hue(channel, 0.38, 0.78), hue(channel, 0.95, 0.92))
        }
    }
}
