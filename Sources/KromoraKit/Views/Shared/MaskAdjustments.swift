import SwiftUI

/// The tabs over a selected mask's values.
enum MaskAdjustmentGroup: String, CaseIterable, Hashable {
    case light = "Light"
    case color = "Color"
    case effects = "Effects"
    case amount = "Amount"

    var controls: [LocalAdjustmentControl] {
        LocalAdjustmentControl.inspectorGroups.first { $0.title == rawValue }?.controls ?? []
    }

    @MainActor
    func values(maskID: UUID, in model: AppViewModel) -> [AdjustmentValue] {
        self == .amount
            ? [.maskAmount(maskID: maskID, in: model)]
            : controls.map { .mask($0, maskID: maskID, in: model) }
    }
}

extension AdjustmentValue {
    /// One local adjustment of one mask. Temperature's neutral is not zero.
    static func mask(_ control: LocalAdjustmentControl, maskID: UUID, in model: AppViewModel)
        -> Self
    {
        maskValue(
            id: "mask.\(control.rawValue)", maskID: maskID, title: control.title,
            range: control.range, neutral: control.neutral,
            step: control == .exposure ? 0.01 : 1, trackStyle: control.trackStyle,
            temperatureScale: control == .temperature
                ? TemperatureSliderMapping(kelvinRange: control.range) : nil,
            in: model,
            value: model.localAdjustmentBinding(control, in: maskID),
            reset: { model.resetMaskAdjustment(control, in: maskID) },
            restore: { original, layer in
                control.setting(control.value(in: original.adjustments), in: &layer.adjustments)
            })
    }

    /// How strongly the mask applies its adjustments, in percent.
    static func maskAmount(maskID: UUID, in model: AppViewModel) -> Self {
        maskValue(
            id: "mask.amount", maskID: maskID, title: "Amount", range: 0...100, neutral: 100,
            in: model,
            value: Binding(
                get: { (model.maskInspectorLayer(id: maskID)?.amount ?? 1) * 100 },
                set: { value in
                    model.updateMask(maskID, debounced: true) { $0.amount = value / 100 }
                }),
            reset: {
                model.endUndoGrouping()
                model.updateMask(maskID) { $0.amount = 1 }
            },
            restore: { original, layer in layer.amount = original.amount }
        ).with(unit: "%")
    }

    /// Tied to the photo and mask it was made for, so a late event cannot reach another.
    static func maskValue(
        id: String, maskID: UUID, scope: String = "", title: String, range: ClosedRange<Double>,
        neutral: Double,
        step: Double = 1, trackStyle: SliderTrackStyle = .neutral,
        temperatureScale: TemperatureSliderMapping? = nil, in model: AppViewModel,
        value: Binding<Double>, reset: @escaping () -> Void,
        restore: @escaping (LocalAdjustmentLayer, inout LocalAdjustmentLayer) -> Void
    ) -> Self {
        let source = model.activeAssetID
        let isCurrent = {
            source != nil && model.activeAssetID == source
                && model.maskInspectorLayer(id: maskID) != nil
        }
        return Self(
            id: id,
            sourceKey: "\(source.map(String.init(describing:)) ?? "")/\(maskID)\(scope)",
            title: title, range: range, neutral: neutral, step: step, trackStyle: trackStyle,
            temperatureScale: temperatureScale,
            value: Binding(
                get: { value.wrappedValue },
                set: { newValue in
                    guard isCurrent() else { return }
                    value.wrappedValue = min(max(newValue, range.lowerBound), range.upperBound)
                }),
            reset: { guard isCurrent() else { return }; reset() },
            beginInteraction: { guard isCurrent() else { return }; model.beginPreviewInteraction() },
            endInteraction: { guard isCurrent() else { return }; model.endPreviewInteraction() },
            captureRestore: {
                let start = model.maskInspectorLayer(id: maskID)
                return {
                    guard isCurrent(), let start else { return }
                    if model.maskInteractionState.draftLayer?.id == maskID {
                        model.updateMask(maskID) { restore(start, &$0) }
                        return
                    }
                    var document = model.document
                    document.localAdjustments = [start]
                    model.restoreControlAfterCancelledDrag(from: document) { original, current in
                        guard let layer = original.localAdjustments.first,
                            let index = current.localAdjustments.firstIndex(where: {
                                $0.id == maskID
                            })
                        else { return }
                        restore(layer, &current.localAdjustments[index])
                    }
                }
            })
    }
}

/// A mask's Light, Color, Effects and Amount values, on a dial or as a list of every value.
struct MaskAdjustmentPanel: View {
    let viewModel: AppViewModel
    let state: MaskEditorState
    let maskID: UUID
    var showsValueList = false

    var body: some View {
        let group = state.group
        let controls = group.values(maskID: maskID, in: viewModel)
        let selection = Binding(
            get: { state.selections[group] ?? "" },
            set: { state.selections[group] = $0 })
        VStack(spacing: 4) {
            EditorSubtabRow(
                selection: Bindable(state).group,
                isHighlighted: { tab in
                    tab.values(maskID: maskID, in: viewModel).contains(where: \.isChanged)
                }) {
                    EmptyView()
                }
            if showsValueList {
                EditorValueList(controls: controls, selection: selection) {
                    EmptyView()
                } trailing: {
                    EmptyView()
                }
            } else {
                EditorAdjustmentControls(controls: controls, selection: selection) {
                    EmptyView()
                } trailing: {
                    EmptyView()
                }
                // Another mask or group starts its row from the beginning.
                .id("\(maskID)/\(group.rawValue)")
            }
        }
    }
}
