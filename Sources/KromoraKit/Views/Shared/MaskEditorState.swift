import Foundation
import Observation

/// One mask, or one part of a mask.
enum MaskTarget: Hashable {
    case mask(UUID)
    case part(UUID, maskID: UUID)

    var maskID: UUID {
        switch self {
        case .mask(let id): id
        case .part(_, let maskID): maskID
        }
    }
}

/// What the mask editor has open over, or in place of, its controls.
enum MaskPresentation: Hashable, Identifiable {
    case list
    /// Closing returns to the list when the options were opened from it.
    case options(MaskTarget, fromList: Bool)

    var id: Self { self }
}

/// The editor's view of the mask selection. Which mask and part are selected belongs to
/// `MaskInteractionState`; this adds whether the photographer is working on a part or on the whole
/// mask, and keeps both through rotation and resizing.
@MainActor
@Observable
final class MaskEditorState {
    var presentation: MaskPresentation?
    var group: MaskAdjustmentGroup = .light
    /// The value on the dial in each group.
    var selections: [MaskAdjustmentGroup: String] = [:]
    private(set) var focusedPartID: UUID?

    @ObservationIgnored private var knownPartIDs: Set<UUID> = []
    @ObservationIgnored private var knownAssetID: PhotoAssetID?

    /// The part whose controls are showing, if it is still in the selected mask.
    func focusedPart(in model: AppViewModel) -> (
        layer: LocalAdjustmentLayer, component: MaskComponent, index: Int
    )? {
        guard let focusedPartID, let layer = selectedLayer(in: model),
            let index = layer.components.firstIndex(where: { $0.id == focusedPartID })
        else { return nil }
        return (layer, layer.components[index], index)
    }

    func selectedLayer(in model: AppViewModel) -> LocalAdjustmentLayer? {
        model.maskInteractionState.selectedLayerID.flatMap(model.maskInspectorLayer(id:))
    }

    /// Part and canvas controls take the place of the mask's adjustments while a part is selected
    /// or a canvas tool is armed, which is how a stroke adds a part that does not exist yet.
    func isShaping(in model: AppViewModel) -> Bool {
        focusedPart(in: model) != nil || model.maskInteractionState.activeTool != .selection
    }

    /// Selects the mask, or opens its options when its adjustments are already showing.
    func tapMask(_ id: UUID, in model: AppViewModel, fromList: Bool = false) {
        if model.maskInteractionState.selectedLayerID == id, !isShaping(in: model) {
            presentation = .options(.mask(id), fromList: fromList)
            return
        }
        focusedPartID = nil
        // A mask still being drawn is not in the document yet, so it cannot be selected again.
        if model.maskInteractionState.draftLayer?.id != id { model.selectMaskLayer(id) }
        if model.maskInteractionState.activeTool != .selection { model.setMaskTool(.selection) }
    }

    /// Selects the part, or opens its options when it is already selected. The overlay keeps
    /// showing the whole mask.
    func tapPart(_ id: UUID, maskID: UUID, in model: AppViewModel, fromList: Bool = false) {
        if focusedPartID == id, model.maskInteractionState.selectedLayerID == maskID {
            presentation = .options(.part(id, maskID: maskID), fromList: fromList)
            return
        }
        model.selectMaskComponent(id, in: maskID)
        focusedPartID = id
        if let part = focusedPart(in: model) { disarmTool(notFitting: part.component, in: model) }
    }

    /// A brush left armed over a part of another kind would paint a new part on the next drag.
    private func disarmTool(notFitting component: MaskComponent, in model: AppViewModel) {
        let fits = switch model.maskInteractionState.activeTool {
        case .selection: true
        case .brush, .erase: component.source.brushDefinition != nil
        case .linear: if case .linear = component.source { true } else { false }
        case .radial: if case .radial = component.source { true } else { false }
        }
        if !fits { model.setMaskTool(.selection) }
    }

    func showOptions(_ target: MaskTarget, fromList: Bool) {
        presentation = .options(target, fromList: fromList)
    }

    func closeOptions() {
        guard case .options(_, let fromList) = presentation else { return }
        presentation = fromList ? .list : nil
    }

    /// Selects a newly added part that still needs shaping, so its controls appear. A smart part
    /// needs none, and its mask's adjustments stay in view.
    func adoptNewParts(in model: AppViewModel) {
        let components = model.document.localAdjustments.flatMap(\.components)
        let ids = Set(components.map(\.id))
        defer {
            knownPartIDs = ids
            knownAssetID = model.activeAssetID
        }
        guard model.activeAssetID == knownAssetID,
            let selected = model.maskInteractionState.selectedComponentID,
            !knownPartIDs.contains(selected),
            let added = components.first(where: { $0.id == selected })
        else { return }
        if case .semantic = added.source { return }
        focusedPartID = added.id
        disarmTool(notFitting: added, in: model)
    }

    func duplicate(_ id: UUID, in model: AppViewModel) {
        model.duplicateMask(id)
        focusedPartID = nil
        knownPartIDs = Set(model.document.localAdjustments.flatMap(\.components).map(\.id))
    }

    /// Forgets everything that belonged to the previous photo.
    func photoChanged(in model: AppViewModel) {
        presentation = nil
        focusedPartID = nil
        knownAssetID = model.activeAssetID
        knownPartIDs = Set(model.document.localAdjustments.flatMap(\.components).map(\.id))
    }
}
