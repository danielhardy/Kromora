import SwiftUI

#if os(iOS)
    import UIKit
#endif

/// A shared description of one editable value. The binding is tied to the photo that was active
/// when the description was made, so a late event from a removed dial cannot reach a new photo.
@MainActor
struct AdjustmentValue: Identifiable {
    let id: String
    let sourceKey: String
    let title: String
    let range: ClosedRange<Double>
    let neutral: Double
    let trackStyle: SliderTrackStyle
    @Binding var value: Double
    let reset: () -> Void
    let beginInteraction: () -> Void
    let endInteraction: () -> Void

    init(
        id: String, sourceKey: String = "", title: String, range: ClosedRange<Double>, neutral: Double,
        trackStyle: SliderTrackStyle = .neutral, value: Binding<Double>,
        reset: @escaping () -> Void, beginInteraction: @escaping () -> Void,
        endInteraction: @escaping () -> Void
    ) {
        self.id = id
        self.sourceKey = sourceKey
        self.title = title
        self.range = range
        self.neutral = neutral
        self.trackStyle = trackStyle
        self._value = value
        self.reset = reset
        self.beginInteraction = beginInteraction
        self.endInteraction = endInteraction
    }

    static func light(_ control: LightControl, in model: AppViewModel) -> Self {
        make(id: "light.\(control.rawValue)", title: control.title, range: control.range,
             neutral: control.neutral, in: model,
             binding: { model.lightBinding(for: control) }, reset: { model.resetLight(control) })
    }

    static func color(_ control: ColorGlobalControl, in model: AppViewModel) -> Self {
        make(id: "color.\(control.rawValue)", title: control.title, range: control.range,
             neutral: control.neutral, trackStyle: control.trackStyle, in: model,
             binding: { model.colorBinding(for: control) }, reset: { model.resetColor(control) })
    }

    static func effects(_ control: EffectsControl, in model: AppViewModel) -> Self {
        make(id: "effects.\(control.rawValue)", title: control.title, range: control.range,
             neutral: control.neutral, in: model,
             binding: { model.effectsBinding(for: control) }, reset: { model.resetEffects(control) })
    }

    static func lightControls(in model: AppViewModel) -> [Self] {
        LightControl.allCases.map { light($0, in: model) }
    }

    static func colorControls(in model: AppViewModel) -> [Self] {
        ColorGlobalControl.allCases.map { color($0, in: model) }
    }

    static func effectsControls(in model: AppViewModel) -> [Self] {
        EffectsControl.allCases.map { effects($0, in: model) }
    }

    private static func make(
        id: String, title: String, range: ClosedRange<Double>, neutral: Double,
        trackStyle: SliderTrackStyle = .neutral, in model: AppViewModel,
        binding: () -> Binding<Double>, reset: @escaping () -> Void
    ) -> Self {
        let source = model.activeAssetID
        let original = binding()
        let guarded = Binding(
            get: { original.wrappedValue },
            set: { newValue in
                guard source != nil, model.activeAssetID == source else { return }
                original.wrappedValue = min(max(newValue, range.lowerBound), range.upperBound)
            }
        )
        return Self(
            id: id,
            sourceKey: source.map(String.init(describing:)) ?? "",
            title: title,
            range: range,
            neutral: neutral,
            trackStyle: trackStyle,
            value: guarded,
            reset: { guard source != nil, model.activeAssetID == source else { return }; reset() },
            beginInteraction: { guard source != nil, model.activeAssetID == source else { return }; model.beginPreviewInteraction() },
            endInteraction: { guard source != nil, model.activeAssetID == source else { return }; model.endPreviewInteraction() }
        )
    }

    var entry: SliderValueEntry {
        SliderValueEntry(range: range, fractionDigits: range.upperBound <= 10 && range.lowerBound >= -10 ? 2 : 0)
    }

    var readout: String { entry.editingText(for: value) }
    var isChanged: Bool { abs(value - neutral) > 1e-9 }
    var valueBinding: Binding<Double> { $value }
}

/// Converts a horizontal position into the fixed range shown by the dial.
enum AdjustmentDialMapping {
    static func value(
        at x: CGFloat, width: CGFloat, in range: ClosedRange<Double>, neutral: Double,
        snapRadius: CGFloat = 0.018
    ) -> Double {
        guard width > 0 else { return neutral }
        let fraction = min(max(x / width, 0), 1)
        let neutralFraction = (neutral - range.lowerBound) / (range.upperBound - range.lowerBound)
        if abs(fraction - neutralFraction) <= snapRadius { return neutral }
        return range.lowerBound + Double(fraction) * (range.upperBound - range.lowerBound)
    }
}

/// Touch sized, fixed-range adjustment control. Compact density retains the familiar 40 pt slider
/// form for the Mac; touch density draws the scale used by the mobile redesign.
struct AdjustmentDial: View {
    enum Density { case touch, compact }

    let control: AdjustmentValue
    var density: Density = .touch
    @State private var isDragging = false
    @State private var dragStartValue: Double?

    var body: some View {
        VStack(spacing: density == .touch ? 4 : 2) {
            AdjustmentReadout(control: control, density: density)
            if density == .touch { dial } else { compactSlider }
        }
        .id(control.sourceKey)
        .onDisappear(perform: cancelInteraction)
        .accessibilityElement(children: .contain)
    }

    private var dial: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack {
                HStack(spacing: 0) {
                    ForEach(0..<61, id: \.self) { tick in
                        Capsule().fill(tickColor(tick))
                            .frame(width: 1, height: tick.isMultiple(of: 5) ? 16 : 8)
                        if tick != 60 { Spacer(minLength: 0) }
                    }
                }
                .padding(.horizontal, 7)
                Circle().fill(.white.opacity(0.7)).frame(width: 5, height: 5)
                    .position(x: markerX(width: width, value: control.neutral), y: 26)
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.accentColor)
                    .frame(width: 4, height: 34)
                    .position(x: markerX(width: width, value: control.value), y: 26)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 6)
                    .onChanged { gesture in
                        if !isDragging {
                            isDragging = true
                            dragStartValue = control.value
                            control.beginInteraction()
                        }
                        let next = AdjustmentDialMapping.value(
                            at: gesture.location.x, width: width,
                            in: control.range, neutral: control.neutral
                        )
                        if next == control.neutral, control.value != control.neutral { neutralHaptic() }
                        control.value = next
                    }
                    .onEnded { _ in finishInteraction() }
            )
            .onTapGesture(count: 2, perform: control.reset)
            .accessibilityLabel(control.title)
            .accessibilityValue(control.readout)
            .accessibilityHint("Swipe up or down to adjust. Double-tap to reset.")
            .accessibilityAdjustableAction { direction in
                control.beginInteraction()
                let step = max((control.range.upperBound - control.range.lowerBound) / 100, 0.01)
                switch direction {
                case .increment: control.value = min(control.value + step, control.range.upperBound)
                case .decrement: control.value = max(control.value - step, control.range.lowerBound)
                @unknown default: break
                }
                control.endInteraction()
            }
        }
        .frame(height: 52)
        .frame(minHeight: 44)
        .overlay(alignment: .bottom) {
            if control.trackStyle != .neutral {
                AdjustmentGradient(style: control.trackStyle)
                    .frame(height: 5).padding(.horizontal, 2)
            }
        }
    }

    private var compactSlider: some View {
        Slider(value: control.valueBinding, in: control.range, onEditingChanged: { editing in
            if editing { control.beginInteraction() } else { control.endInteraction() }
        })
        .frame(minHeight: 44)
        .accessibilityLabel(control.title)
    }

    private func tickColor(_ tick: Int) -> Color {
        let value = control.range.lowerBound + Double(tick) / 60 * (control.range.upperBound - control.range.lowerBound)
        let active = control.isChanged && ((value >= control.neutral && value <= control.value)
            || (value <= control.neutral && value >= control.value))
        return active ? Color.accentColor.opacity(0.9) : Color.secondary.opacity(0.65)
    }

    private func markerX(width: CGFloat, value: Double) -> CGFloat {
        7 + CGFloat((value - control.range.lowerBound) / (control.range.upperBound - control.range.lowerBound)) * (width - 14)
    }

    private func finishInteraction() {
        guard isDragging else { return }
        isDragging = false
        dragStartValue = nil
        control.endInteraction()
    }

    private func cancelInteraction() {
        guard isDragging else { return }
        if let dragStartValue { control.value = dragStartValue }
        finishInteraction()
    }

    private func neutralHaptic() {
        #if os(iOS)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }
}

struct AdjustmentReadout: View {
    let control: AdjustmentValue
    var density: AdjustmentDial.Density = .touch

    var body: some View {
        HStack(spacing: 8) {
            Text(control.title)
                .font(.system(size: density == .touch ? 17 : 13, weight: .semibold))
                .lineLimit(1)
            Spacer(minLength: 4)
            SliderValueField(
                title: control.title, value: control.valueBinding, entry: control.entry,
                readout: control.readout, width: density == .touch ? 76 : 68,
                font: .system(size: density == .touch ? 22 : 13, weight: .semibold, design: .monospaced),
                onEditingChanged: { editing in
                    if editing { control.beginInteraction() } else { control.endInteraction() }
                }
            )
            .frame(minWidth: 44, minHeight: 44)
            Button(action: control.reset) {
                Image(systemName: "arrow.counterclockwise")
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Reset \(control.title)")
        }
        .frame(minHeight: 44)
    }
}

struct AdjustmentItemRow: View {
    let controls: [AdjustmentValue]
    @Binding var selection: String

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(controls) { control in
                    Button {
                        selection = control.id
                    } label: {
                        Text(control.title)
                            .font(.system(size: 14, weight: selection == control.id ? .semibold : .regular))
                            .foregroundStyle(control.isChanged ? Color.accentColor : .primary)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 44)
                            .background(selection == control.id ? Color.secondary.opacity(0.22) : .clear,
                                        in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selection == control.id ? .isSelected : [])
                }
            }
        }
        .scrollIndicators(.hidden)
        .frame(minHeight: 44)
    }
}

private struct AdjustmentGradient: View {
    let style: SliderTrackStyle

    var body: some View {
        LinearGradient(colors: colors, startPoint: .leading, endPoint: .trailing)
            .clipShape(Capsule())
    }

    private var colors: [Color] {
        switch style {
        case .neutral: [.secondary, .secondary]
        case .temperature: [.blue, .gray, .orange]
        case .tint: [.green, .gray, .pink]
        case .saturation: [.gray.opacity(0.35), .gray, .cyan, .orange]
        case .vibrance: [.gray.opacity(0.35), .gray, .blue, .purple]
        case .hue: [.red, .yellow, .green, .cyan, .blue, .purple, .red]
        case .localizedHue(let center, _): [Color(hue: center - 0.08, saturation: 0.9, brightness: 0.9), .gray, Color(hue: center + 0.08, saturation: 0.9, brightness: 0.9)]
        case .channelSaturation(let hue): [.gray, Color(hue: hue, saturation: 0.4, brightness: 0.75), Color(hue: hue, saturation: 1, brightness: 0.95)]
        }
    }
}
