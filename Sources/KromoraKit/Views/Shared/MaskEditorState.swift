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

/// What a chosen kind of mask becomes.
enum MaskChooserTarget: Hashable {
    case newMask
    case part(maskID: UUID, mode: MaskCombineMode)
}

/// What the mask editor has open over, or in place of, its controls.
enum MaskPresentation: Hashable, Identifiable {
    case list
    case chooser(MaskChooserTarget)
    /// Closing returns to the list when the options were opened from it.
    case options(MaskTarget, fromList: Bool)

    var id: Self { self }
}

extension ColorRangeDefinition {
    /// True while the part still holds only the sample it was created with.
    var hasPlaceholderSample: Bool {
        let initial = ColorRangeDefinition().samples
        guard samples.count == 1, let sample = samples.first, let first = initial.first else {
            return false
        }
        return sample.red == first.red && sample.green == first.green && sample.blue == first.blue
    }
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
    /// The value on the dial for the selected part or brush.
    var partSelection = ""
    /// What a cancelled analysis left to say, which no other state remembers.
    private(set) var notice: String?
    /// The color sample whose color well is showing.
    var editingSampleID: UUID?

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
        notice = nil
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
        notice = nil
        editingSampleID = nil
        if let part = focusedPart(in: model) { armTool(for: part.component, in: model) }
    }

    /// The tool that shapes the part, so the next drag on the photo edits what is selected. A
    /// subtracting brush part is continued by erasing; other kinds leave the canvas to navigation.
    private func armTool(for component: MaskComponent, in model: AppViewModel) {
        let tool: MaskInteractionState.Tool = switch component.source {
        case .brush: component.mode == .subtract ? .erase : .brush
        case .linear: .linear
        case .radial: .radial
        case .semantic, .luminance, .color, .depth: .selection
        }
        if model.maskInteractionState.activeTool != tool { model.setMaskTool(tool) }
    }

    // MARK: - Adding

    /// Why a kind cannot be added to the open photo, or `nil` when it can. Kromora reads no depth
    /// maps yet (`DefaultLocalMaskResolver` rejects every depth part), so no photo has depth data.
    static func unavailableReason(for kind: MaskCreationKind) -> String? {
        kind == .depth ? "Depth needs depth data, which this photo does not have." : nil
    }

    func showChooser(_ target: MaskChooserTarget) {
        notice = nil
        presentation = .chooser(target)
    }

    /// Adds a mask, or a part to one, and closes the chooser.
    func add(_ kind: MaskCreationKind, to target: MaskChooserTarget, in model: AppViewModel) {
        guard Self.unavailableReason(for: kind) == nil else { return }
        presentation = nil
        notice = nil
        focusedPartID = nil
        editingSampleID = nil
        switch target {
        case .newMask:
            model.setMaskTool(.selection)
            model.createMaskOfKind(kind)
        case .part(let maskID, let mode):
            model.selectMaskLayer(maskID)
            if kind == .brush {
                // The stroke creates the part, as pressing B or E does on the Mac.
                model.setMaskTool(mode == .subtract ? .erase : .brush)
                return
            }
            model.setMaskTool(.selection)
            if kind.isSmart {
                model.addSmartMaskComponent(to: maskID, kind: kind, mode: mode)
            } else {
                model.addMaskComponent(to: maskID, kind: kind, mode: mode)
            }
        }
    }

    func cancelFinding(in model: AppViewModel) {
        guard let request = model.maskingWorkflow.discoveryState.request else { return }
        model.cancelMaskAnalysis()
        notice = "Finding the \(request.title.lowercased()) was cancelled. Nothing was added."
    }

    // MARK: - Color samples

    /// The color part that a tap on the photo adds a sample to.
    func colorSamplingPart(in model: AppViewModel) -> (maskID: UUID, partID: UUID)? {
        guard model.maskInteractionState.activeTool == .selection,
            !model.maskInteractionState.hasDraft,
            let part = focusedPart(in: model), part.component.isEnabled,
            case .color(let definition) = part.component.source, definition.samples.count < 8
        else { return nil }
        return (part.layer.id, part.component.id)
    }

    /// Reads the photo's own color under a canvas point and adds it to the selected color part.
    func sampleColor(
        at point: CGPoint, viewportSize: CGSize, backingScale: CGFloat, in model: AppViewModel
    ) async {
        guard let target = colorSamplingPart(in: model), let source = model.maskingSource,
            let sourcePoint = GeometryPointMapping(
                sourceSize: source.nativeExtent, rotation: model.document.rotation,
                crop: model.document.crop
            ).retouchPoint(
                forViewport: point, navigation: model.canvasNavigation,
                viewportSize: viewportSize, backingScale: backingScale)
        else { return }
        let asset = model.activeAssetID
        guard let sample = await MaskColorSampler.sample(source: source, at: sourcePoint),
            model.activeAssetID == asset
        else { return }
        addColorSample(sample, maskID: target.maskID, partID: target.partID, in: model)
    }

    /// The first sample takes the place of the placeholder a new color part starts with.
    func addColorSample(
        _ sample: ColorRangeSample, maskID: UUID, partID: UUID, in model: AppViewModel
    ) {
        model.endUndoGrouping()
        model.updateMaskComponent(partID, in: maskID) { component in
            guard case .color(var value) = component.source else { return }
            if value.hasPlaceholderSample { value.samples = [] }
            guard value.samples.count < 8 else { return }
            value.samples.append(sample)
            component.source = .color(value)
        }
    }

    /// A color part keeps at least one sample.
    func removeColorSample(
        _ sampleID: UUID, maskID: UUID, partID: UUID, in model: AppViewModel
    ) {
        model.endUndoGrouping()
        model.updateMaskComponent(partID, in: maskID) { component in
            guard case .color(var value) = component.source, value.samples.count > 1 else { return }
            value.samples.removeAll { $0.id == sampleID }
            component.source = .color(value)
        }
        if editingSampleID == sampleID { editingSampleID = nil }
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
        armTool(for: added, in: model)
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
        notice = nil
        editingSampleID = nil
        knownAssetID = model.activeAssetID
        knownPartIDs = Set(model.document.localAdjustments.flatMap(\.components).map(\.id))
    }
}
