import SwiftUI

/// What the touch curve editor is showing. It outlives layout changes, so rotating or resizing keeps
/// the tab, channel and selection.
@MainActor
@Observable
final class ToneCurvePanelState {
    enum Tab: String, CaseIterable, Sendable {
        case basic = "Basic"
        case curve = "Curve"
    }

    var tab = Tab.basic
    var channel = ToneCurveChannel.master {
        didSet { if channel != oldValue { pointIndex = nil } }
    }
    var showsRegions = false
    /// Whether the curve covers the photo. A side panel always shows it.
    var isCurveVisible = true
    var region = ToneCurveRegion.shadows
    var pointIndex: Int?
    /// The dial edits In rather than Out.
    var editsInput = false

    /// The chosen point, or the first interior one.
    func selectedPointIndex(count: Int) -> Int {
        guard count > 0 else { return 0 }
        guard let pointIndex else { return count > 2 ? 1 : 0 }
        return min(max(pointIndex, 0), count - 1)
    }

    func selectPoint(nearestInput input: Double, in curve: LightToneCurve) {
        let index = curve.points.indices.min {
            abs(curve.points[$0].input - input) < abs(curve.points[$1].input - input)
        }
        if pointIndex != index { pointIndex = index }
    }
}

extension AdjustmentValue {
    static func toneRegion(_ region: ToneCurveRegion, in model: AppViewModel) -> Self {
        make(id: "curve.region.\(region.rawValue.lowercased())", title: region.rawValue,
             range: ParametricToneCurve.amountRange, neutral: 0, in: model,
             binding: { model.toneRegionAmountBinding(region) },
             reset: { model.resetToneRegionAmount(region) },
             restore: { original, document in
                 document.light.parametricCurve[keyPath: region.amountKeyPath] =
                     original.light.parametricCurve[keyPath: region.amountKeyPath]
             })
    }

    static func toneSplit(_ region: ToneCurveRegion, in model: AppViewModel) -> Self {
        make(id: "curve.split.\(region.rawValue.lowercased())", title: region.splitTitle,
             range: ParametricToneCurve.splitRange,
             neutral: ParametricToneCurve.neutral[keyPath: region.splitKeyPath], step: 0.01,
             in: model,
             binding: { model.toneRegionSplitBinding(region) },
             reset: { model.resetToneRegionSplit(region) },
             restore: { original, document in
                 document.light.parametricCurve[keyPath: region.splitKeyPath] =
                     original.light.parametricCurve[keyPath: region.splitKeyPath]
             })
    }

    /// The In or Out of the point at `index`, on the whole 0...1 scale. Neighbors limit it.
    static func tonePoint(
        at index: Int, isInput: Bool, channel: ToneCurveChannel, in model: AppViewModel
    ) -> Self {
        func point() -> LightCurvePoint? {
            let points = model.document.light.toneCurve(for: channel).points
            return points.indices.contains(index) ? points[index] : nil
        }
        let start = point()
        // Neutral is the identity diagonal: the value that makes In and Out equal.
        let neutral = (isInput ? start?.output : start?.input) ?? 0
        return make(
            id: "curve.\(channel.rawValue.lowercased()).\(index).\(isInput ? "in" : "out")",
            title: "Tone curve point \(isInput ? "input" : "output")", range: 0...1,
            neutral: neutral, step: 0.01, in: model,
            binding: {
                Binding(
                    get: { (isInput ? point()?.input : point()?.output) ?? 0 },
                    set: { value in
                        guard let current = point() else { return }
                        model.setToneCurvePoint(
                            current, input: isInput ? value : nil,
                            output: isInput ? nil : value, channel: channel)
                    })
            },
            reset: {
                guard let current = point() else { return }
                model.beginPreviewInteraction()
                model.setToneCurvePoint(
                    current, input: isInput ? neutral : nil, output: isInput ? nil : neutral,
                    channel: channel)
                model.endPreviewInteraction()
            },
            restore: { original, document in
                document.light.setToneCurve(original.light.toneCurve(for: channel), for: channel)
            })
    }
}

/// The text tabs over a tool's controls, with the tool's icon buttons at the end.
struct EditorSubtabRow<Trailing: View>: View {
    @Bindable var state: ToneCurvePanelState
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 4) {
            ForEach(ToneCurvePanelState.Tab.allCases, id: \.self) { tab in
                let isSelected = state.tab == tab
                Button {
                    state.tab = tab
                } label: {
                    Text(tab.rawValue)
                        .font(.body.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? Color.primary : .secondary)
                        .padding(.horizontal, 10)
                        .frame(minWidth: 56, minHeight: 44)
                        .overlay(alignment: .bottom) {
                            if isSelected {
                                Rectangle().fill(KromoraTheme.primaryAccent).frame(height: 2)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier("editor-tab-\(tab.rawValue.lowercased())")
            }
            Spacer(minLength: 0)
            trailing
        }
        .padding(.horizontal, 8)
    }
}

/// The curve tab's buttons: show or hide the curve over the photo, and the single Regions switch.
struct ToneCurveTabActions: View {
    let viewModel: AppViewModel
    @Bindable var state: ToneCurvePanelState
    /// False in a side panel, where the curve covers nothing.
    var showsVisibility = true

    var body: some View {
        if showsVisibility {
            button(
                state.isCurveVisible ? "Hide Curve" : "Show Curve",
                systemImage: state.isCurveVisible ? "eye" : "eye.slash",
                identifier: "curve-visibility"
            ) { state.isCurveVisible.toggle() }
        }
        let isApplied = !viewModel.document.light.parametricCurve.isIdentity
        Button {
            state.showsRegions.toggle()
        } label: {
            Image(systemName: "point.bottomleft.forward.to.point.topright.scurvepath")
                .font(.system(size: 18))
                .foregroundStyle(state.showsRegions ? Color(white: 0.08) : .primary)
                .frame(width: 44, height: 44)
                .background {
                    if state.showsRegions { Circle().fill(KromoraTheme.primaryAccent) }
                }
                .overlay(alignment: .topTrailing) {
                    if isApplied && !state.showsRegions {
                        Circle().fill(KromoraTheme.primaryAccent)
                            .frame(width: 7, height: 7).padding(8)
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Regions")
        .accessibilityValue(isApplied ? "Applied" : "")
        .accessibilityAddTraits(state.showsRegions ? .isSelected : [])
        .accessibilityIdentifier("curve-regions")
    }

    private func button(
        _ title: String, systemImage: String, identifier: String, action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 18))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
    }
}

/// The readout, dial and chips under the curve: the selected point's In and Out, or the selected
/// region's amount and split.
struct ToneCurveControls: View {
    let viewModel: AppViewModel
    @Bindable var state: ToneCurvePanelState
    /// A narrow panel puts the point stepper and In / Out on two rows.
    var wraps = false

    var body: some View {
        VStack(spacing: 4) {
            if state.showsRegions {
                regionControls
            } else {
                pointControls
            }
        }
    }

    // MARK: Points

    private var points: [LightCurvePoint] {
        viewModel.document.light.toneCurve(for: state.channel).points
    }

    @ViewBuilder
    private var pointControls: some View {
        let count = points.count
        let index = state.selectedPointIndex(count: count)
        Group {
            if wraps {
                VStack(spacing: 4) {
                    HStack {
                        stepper(index: index, count: count)
                        Spacer()
                        deleteButton(index: index, count: count)
                    }
                    HStack {
                        value(index: index, isInput: true)
                        Spacer()
                        value(index: index, isInput: false)
                    }
                }
            } else {
                HStack(spacing: 2) {
                    stepper(index: index, count: count)
                    Spacer(minLength: 2)
                    value(index: index, isInput: true)
                    value(index: index, isInput: false)
                    deleteButton(index: index, count: count)
                }
            }
        }
        .padding(.horizontal, wraps ? 0 : 8)
        let selected = AdjustmentValue.tonePoint(
            at: index, isInput: state.editsInput, channel: state.channel, in: viewModel)
        AdjustmentScale(control: selected)
            .id(selected.identity)
            .padding(.horizontal, wraps ? 0 : 14)
        channelChips
    }

    private func stepper(index: Int, count: Int) -> some View {
        HStack(spacing: 0) {
            iconButton("Previous Point", "chevron.left", "curve-point-previous") {
                state.pointIndex = index - 1
            }
            .disabled(index <= 0)
            Text("Point \(index + 1) of \(count)")
                .font(.footnote.monospacedDigit())
                .lineLimit(1)
                .fixedSize()
            iconButton("Next Point", "chevron.right", "curve-point-next") {
                state.pointIndex = index + 1
            }
            .disabled(index >= count - 1)
        }
    }

    private func deleteButton(index: Int, count: Int) -> some View {
        iconButton("Delete point", "trash", "curve-point-delete") {
            guard points.indices.contains(index) else { return }
            viewModel.deleteToneCurvePoint(points[index], channel: state.channel)
            state.pointIndex = index - 1
        }
        .disabled(index <= 0 || index >= count - 1)
    }

    /// The first tap aims the dial at this value; a tap on the aimed value types it.
    @ViewBuilder
    private func value(index: Int, isInput: Bool) -> some View {
        let control = AdjustmentValue.tonePoint(
            at: index, isInput: isInput, channel: state.channel, in: viewModel)
        let isSelected = state.editsInput == isInput
        let title = isInput ? "In" : "Out"
        HStack(spacing: 4) {
            Text(title).font(.footnote)
            if isSelected {
                SliderValueField(
                    title: control.title, value: control.valueBinding,
                    entry: SliderValueEntry(
                        range: ToneCurveEditing.range(
                            forPointAt: index, isInput: isInput,
                            in: viewModel.document.light.toneCurve(for: state.channel)),
                        step: 0.01, fractionDigits: 2),
                    readout: control.readout, width: 44,
                    font: .title3.weight(.semibold).monospacedDigit(),
                    foreground: KromoraTheme.primaryAccent, minHeight: 44,
                    onEditingChanged: { editing in
                        if editing { control.beginInteraction() } else { control.endInteraction() }
                    }
                )
                .id(control.identity)
            } else {
                Button {
                    state.editsInput = isInput
                } label: {
                    Text(control.readout)
                        .font(.title3.weight(.semibold).monospacedDigit())
                        .frame(width: 44, alignment: .trailing)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(control.title)
                .accessibilityValue(control.readout)
                .accessibilityHint("Selects this value for the dial")
            }
        }
        .padding(.horizontal, 8)
        .background {
            if isSelected {
                RoundedRectangle(cornerRadius: 10).fill(Color.secondary.opacity(0.22))
            }
        }
    }

    private var channelChips: some View {
        HStack(spacing: 0) {
            ForEach(ToneCurveChannel.allCases) { channel in
                chip(
                    channel.rawValue, isSelected: state.channel == channel,
                    isChanged: !viewModel.document.light.toneCurve(for: channel).isIdentity,
                    identifier: "curve-channel-\(channel.rawValue.lowercased())"
                ) { state.channel = channel }
                Spacer(minLength: 0)
            }
            iconButton(
                "Reset \(state.channel.rawValue) tone curve", "arrow.counterclockwise",
                "curve-reset-channel"
            ) {
                viewModel.resetToneCurve(state.channel)
                state.pointIndex = nil
            }
            .disabled(viewModel.document.light.toneCurve(for: state.channel).isIdentity)
        }
        .padding(.horizontal, wraps ? 0 : 8)
    }

    // MARK: Regions

    @ViewBuilder
    private var regionControls: some View {
        let region = state.region
        let amount = AdjustmentValue.toneRegion(region, in: viewModel)
        let split = AdjustmentValue.toneSplit(region, in: viewModel)
        HStack(spacing: 8) {
            AdjustmentReadout(control: amount)
            HStack(spacing: 4) {
                Text("Split").font(.footnote).foregroundStyle(.secondary)
                SliderValueField(
                    title: split.title, value: split.valueBinding, entry: split.entry,
                    readout: split.readout, width: 40,
                    font: .footnote.monospacedDigit(), minHeight: 44,
                    onEditingChanged: { editing in
                        if editing { split.beginInteraction() } else { split.endInteraction() }
                    }
                )
                .id(split.identity)
            }
        }
        .padding(.horizontal, wraps ? 0 : 14)
        AdjustmentScale(control: amount)
            .id(amount.identity)
            .padding(.horizontal, wraps ? 0 : 14)
        HStack(spacing: 0) {
            ForEach(ToneCurveRegion.allCases) { item in
                chip(
                    item.rawValue, isSelected: state.region == item,
                    isChanged: viewModel.document.light
                        .parametricCurve[keyPath: item.amountKeyPath] != 0,
                    identifier: "curve-region-\(item.rawValue.lowercased())"
                ) { state.region = item }
                if item != ToneCurveRegion.allCases.last { Spacer(minLength: 0) }
            }
        }
        .padding(.horizontal, wraps ? 0 : 8)
    }

    // MARK: Pieces

    private func chip(
        _ title: String, isSelected: Bool, isChanged: Bool, identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font((wraps ? Font.caption : .subheadline).weight(isSelected ? .semibold : .regular))
                .foregroundStyle(
                    isSelected
                        ? Color.primary : isChanged ? KromoraTheme.primaryAccent : .secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .padding(.horizontal, wraps ? 6 : 12)
                .frame(minWidth: 44, minHeight: 44)
                .background(
                    isSelected ? Color.secondary.opacity(0.22) : .clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }

    private func iconButton(
        _ title: String, _ systemImage: String, _ identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .frame(width: wraps ? 44 : 34, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityIdentifier(identifier)
    }
}
