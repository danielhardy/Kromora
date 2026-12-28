import SwiftUI

/// What the Color tool is showing. It outlives layout changes, so rotating or resizing keeps the
/// tab, swatch, wheel and values.
@MainActor
@Observable
final class ColorToolState {
    enum Tab: String, CaseIterable, Sendable {
        case basic = "Basic"
        case mixer = "Mixer"
        case grading = "Grading"
    }

    /// The value on the grading dial: one of the chosen wheel's two, or one for all three.
    enum GradingItem: Hashable, Sendable {
        case wheel(ColorGradingControl)
        case global(ColorGradingGlobalControl)

        static let allCases: [Self] =
            ColorGradingControl.allCases.map(Self.wheel)
            + ColorGradingGlobalControl.allCases.map(Self.global)
    }

    var tab = Tab.basic
    var channel = ColorMixerChannelName.red
    var mixerControl = ColorMixerControl.hue
    var zone = ColorGradingZone.shadows
    var gradingItem = GradingItem.wheel(.hue)
}

extension AdjustmentValue {
    static func mixer(
        _ channel: ColorMixerChannelName, _ control: ColorMixerControl, in model: AppViewModel
    ) -> Self {
        var value = make(
            id: "mixer.\(channel.rawValue).\(control.rawValue)", title: control.title,
            range: control.range, neutral: control.neutral,
            trackStyle: control.trackStyle(for: channel), in: model,
            binding: { model.mixerBinding(for: channel, control: control) },
            reset: { model.resetMixer(channel, control) },
            restore: { original, document in document.color.mixer = original.color.mixer })
        value.subject = channel.title
        return value
    }

    static func grading(
        _ item: ColorToolState.GradingItem, zone: ColorGradingZone, in model: AppViewModel
    ) -> Self {
        let restore: (EditDocument, inout EditDocument) -> Void = { original, document in
            document.color.grading = original.color.grading
        }
        switch item {
        case .wheel(let control):
            var value = make(
                id: "grading.\(zone.rawValue).\(control.rawValue)", title: control.title,
                range: control.range, neutral: control.neutral, trackStyle: control.trackStyle,
                in: model, binding: { model.gradingBinding(for: zone, control: control) },
                reset: { model.resetGrading(zone, control) }, restore: restore)
            value.subject = zone.title
            if control == .hue { value.unit = "°" }
            return value
        case .global(let control):
            return make(
                id: "grading.\(control.rawValue)", title: control.title, range: control.range,
                neutral: control.neutral, in: model,
                binding: { model.gradingGlobalBinding(for: control) },
                reset: { model.resetGrading(control) }, restore: restore)
        }
    }
}

/// The whole-tool reset at the end of the Mixer and Grading tabs.
struct ColorToolResetAction: View {
    let viewModel: AppViewModel
    let tab: ColorToolState.Tab

    var body: some View {
        if tab != .basic {
            let isMixer = tab == .mixer
            Button("Reset") {
                if isMixer { viewModel.resetAllMixer() } else { viewModel.resetAllGrading() }
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 10)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            .disabled(isMixer ? !viewModel.hasMixerAdjustments : !viewModel.hasGradingAdjustments)
            .accessibilityLabel(isMixer ? "Reset Mixer" : "Reset Grading")
            .accessibilityIdentifier(isMixer ? "editor-reset-mixer" : "editor-reset-grading")
        }
    }
}

struct ColorMixerHint: View {
    var body: some View {
        Text("Tap a color in the photo to select it")
            .font(.footnote)
            .foregroundStyle(.secondary)
    }
}

/// The dial for one color, its eight swatches, and Hue, Saturation and Luminance.
struct ColorMixerEditor: View {
    let viewModel: AppViewModel
    @Bindable var state: ColorToolState
    /// Two rows of four, for a narrow panel.
    var wraps = false

    var body: some View {
        let controls = ColorMixerControl.allCases.map {
            AdjustmentValue.mixer(state.channel, $0, in: viewModel)
        }
        VStack(spacing: 4) {
            AdjustmentDial(control: AdjustmentValue.mixer(
                state.channel, state.mixerControl, in: viewModel))
                .padding(.horizontal, wraps ? 0 : 14)
            ColorMixerSwatches(viewModel: viewModel, state: state, wraps: wraps)
                .padding(.horizontal, wraps ? 0 : 10)
            AdjustmentItemRow(
                controls: controls,
                selection: Binding(
                    get: { "mixer.\(state.channel.rawValue).\(state.mixerControl.rawValue)" },
                    set: { id in
                        if let control = ColorMixerControl.allCases.first(where: {
                            id.hasSuffix(".\($0.rawValue)")
                        }) {
                            state.mixerControl = control
                        }
                    }),
                itemPadding: wraps ? 10 : 18, spacing: wraps ? 4 : 12)
            .defaultScrollAnchor(.center, for: .alignment)
        }
    }
}

/// Each swatch shows the value of the control on the dial; a dot marks a color changed elsewhere.
struct ColorMixerSwatches: View {
    let viewModel: AppViewModel
    @Bindable var state: ColorToolState
    var wraps = false

    var body: some View {
        let channels = ColorMixerChannelName.allCases
        VStack(spacing: 4) {
            if wraps {
                row(Array(channels.prefix(4)))
                row(Array(channels.dropFirst(4)))
            } else {
                row(channels)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Color mixer channels")
    }

    private func row(_ channels: [ColorMixerChannelName]) -> some View {
        HStack(spacing: 0) {
            ForEach(channels, id: \.self) { channel in
                swatch(channel)
            }
        }
    }

    private func swatch(_ channel: ColorMixerChannelName) -> some View {
        let isSelected = state.channel == channel
        let value = viewModel.mixerValue(for: channel, control: state.mixerControl)
        let isChanged = !viewModel.mixerChannelValue(channel).isIdentity
        let readout = value.rounded() == 0 ? "" : String(format: "%+.0f", value)
        return Button {
            state.channel = channel
        } label: {
            VStack(spacing: 2) {
                Circle()
                    .fill(channel.swatchColor)
                    .frame(width: 28, height: 28)
                    .padding(4)
                    .overlay {
                        if isSelected { Circle().strokeBorder(Color.primary, lineWidth: 2) }
                    }
                Group {
                    if !readout.isEmpty {
                        Text(readout)
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(isSelected ? Color.primary : KromoraTheme.primaryAccent)
                            .lineLimit(1)
                            .fixedSize()
                    } else if isChanged {
                        Circle().fill(KromoraTheme.primaryAccent).frame(width: 6, height: 6)
                    } else {
                        Color.clear
                    }
                }
                .frame(height: 14)
            }
            .frame(maxWidth: .infinity, minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(channel.title) mixer channel")
        .accessibilityValue(isChanged ? (readout.isEmpty ? "Edited" : readout) : "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("mixer-channel-\(channel.rawValue)")
    }
}

/// Three wheels over the dial for Hue, Saturation, Blending and Balance.
struct ColorGradingEditor: View {
    let viewModel: AppViewModel
    @Bindable var state: ColorToolState
    var wheelDiameter: CGFloat = 108
    /// Tighter rows for a narrow panel.
    var isNarrow = false

    var body: some View {
        let controls = ColorToolState.GradingItem.allCases.map {
            AdjustmentValue.grading($0, zone: state.zone, in: viewModel)
        }
        let selected = AdjustmentValue.grading(state.gradingItem, zone: state.zone, in: viewModel)
        VStack(spacing: 4) {
            HStack(alignment: .top, spacing: 0) {
                // Dark to light, as the design orders them.
                ForEach(ColorGradingZone.allCases, id: \.self) { zone in
                    ColorGradingWheelTile(
                        viewModel: viewModel, state: state, zone: zone, diameter: wheelDiameter
                    )
                    // Another photo discards a drag in progress with the old wheel.
                    .id("\(String(describing: viewModel.activeAssetID))/\(zone.rawValue)")
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, isNarrow ? 0 : 8)
            AdjustmentDial(control: selected)
                .padding(.horizontal, isNarrow ? 0 : 14)
            AdjustmentItemRow(
                controls: controls,
                selection: Binding(
                    get: { selected.id },
                    set: { id in
                        guard let index = controls.firstIndex(where: { $0.id == id }) else { return }
                        state.gradingItem = ColorToolState.GradingItem.allCases[index]
                    }),
                itemPadding: isNarrow ? 8 : 14, spacing: isNarrow ? 2 : 6)
            .defaultScrollAnchor(.center, for: .alignment)
        }
    }
}

/// One wheel and its name. A tap chooses it; only a drag writes hue and saturation.
private struct ColorGradingWheelTile: View {
    let viewModel: AppViewModel
    @Bindable var state: ColorToolState
    let zone: ColorGradingZone
    let diameter: CGFloat

    var body: some View {
        let isSelected = state.zone == zone
        let isChanged = !viewModel.gradingWheelValue(zone).isIdentity
        let source = viewModel.activeAssetID
        let original = viewModel.gradingWheelBinding(for: zone)
        VStack(spacing: 6) {
            ColorGradingWheelControl(
                title: zone.title,
                wheel: Binding(
                    get: { original.wrappedValue },
                    set: { value in
                        guard viewModel.activeAssetID == source else { return }
                        original.wrappedValue = value
                    }),
                reset: { viewModel.resetGrading(zone) },
                beginInteraction: {
                    state.zone = zone
                    viewModel.beginPreviewInteraction()
                },
                endInteraction: viewModel.endPreviewInteraction,
                cancellationRestore: {
                    let start = viewModel.document
                    return {
                        guard viewModel.activeAssetID == source else { return }
                        viewModel.restoreGradingAfterCancelledDrag(from: start)
                    }
                },
                minimumDistance: 4,
                showsColorThumb: true,
                accessibilityHint: "Drag in the wheel to set hue and saturation."
            )
            .frame(width: diameter, height: diameter)
            .padding(4)
            .overlay {
                if isSelected {
                    Circle().strokeBorder(KromoraTheme.primaryAccent, lineWidth: 2)
                }
            }
            .onTapGesture(count: 2) { viewModel.resetGrading(zone) }
            .onTapGesture { state.zone = zone }
            Button {
                state.zone = zone
            } label: {
                Text(zone.title)
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(
                        isSelected
                            ? Color.primary : isChanged ? KromoraTheme.primaryAccent : .secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .frame(minWidth: 44, minHeight: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(isChanged ? "Edited" : "")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityIdentifier("grading-zone-\(zone.rawValue)")
        }
    }
}
