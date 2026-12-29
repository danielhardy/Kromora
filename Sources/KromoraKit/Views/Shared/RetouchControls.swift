import SwiftUI

/// What the Retouch tool is showing. The tool and the selection live in
/// `RetouchInteractionState`; this holds only what the controls add, and outlives layout changes.
@MainActor
@Observable
final class RetouchPanelState {
    enum NudgeTarget: String, CaseIterable, Sendable {
        case spot = "Spot", source = "Source"
    }

    var spotValue = RetouchValue.size
    var eyeValue = RetouchValue.pupilSize
    var isNudging = false
    var nudgeTarget = NudgeTarget.spot
}

/// The retouch values that share the dial.
enum RetouchValue: String, CaseIterable, Sendable {
    case size, feather, opacity, pupilSize, darkening, width, height

    static let spotValues: [Self] = [.size, .feather, .opacity]
    static let eyeValues: [Self] = [.pupilSize, .darkening, .width, .height]

    var title: String {
        switch self {
        case .size: "Size"
        case .feather: "Feather"
        case .opacity: "Opacity"
        case .pupilSize: "Pupil Size"
        case .darkening: "Darkening"
        case .width: "Width"
        case .height: "Height"
        }
    }

    /// Stored values are fractions; the dial shows whole numbers.
    var scale: Double {
        switch self {
        case .size: 500
        case .feather, .opacity: 100
        case .pupilSize, .darkening: 1
        case .width, .height: 1000
        }
    }

    var range: ClosedRange<Double> {
        switch self {
        case .size: 1...125
        case .width, .height: 1...100
        case .feather, .opacity, .pupilSize, .darkening: 0...100
        }
    }

    var neutral: Double {
        switch self {
        case .size: 6
        case .feather: 35
        case .opacity: 100
        case .pupilSize, .darkening: 50
        case .width: 15
        case .height: 10
        }
    }

    var unit: String {
        switch self {
        case .feather, .opacity, .pupilSize, .darkening: "%"
        case .size, .width, .height: ""
        }
    }

    /// The stored field of a spot or, with nothing selected, of the brush.
    fileprivate var spotPath: WritableKeyPath<RetouchSpot, Double>? {
        switch self {
        case .size: \.region.radius
        case .feather: \.feather
        case .opacity: \.opacity
        default: nil
        }
    }

    fileprivate var eyePath: WritableKeyPath<EyeCorrection, Double>? {
        switch self {
        case .pupilSize: \.pupilSize
        case .darkening: \.darken
        case .width: \.radiusX
        case .height: \.radiusY
        default: nil
        }
    }
}

extension AdjustmentValue {
    /// Size, Feather and Opacity edit the selected spot, and the brush that paints the next one.
    /// The eye values need a selected eye. Both are tied to the photo and the item they started on.
    static func retouch(_ item: RetouchValue, in model: AppViewModel) -> Self {
        let source = model.activeAssetID
        let workflow = model.retouchWorkflow
        let state = workflow.interactionState
        let isEye = RetouchValue.eyeValues.contains(item)
        let id = isEye ? state.selectedEyeID : state.selectedSpotID
        let isCurrent: @MainActor () -> Bool = {
            source != nil && model.activeAssetID == source
                && id == (isEye ? state.selectedEyeID : state.selectedSpotID)
        }
        let spot = isEye ? nil : workflow.selectedSpot
        let eye = isEye ? workflow.selectedEye : nil

        let brush: @MainActor () -> Double = {
            switch item {
            case .size: state.radius
            case .feather: state.feather
            default: state.opacity
            }
        }
        let setBrush: @MainActor (Double) -> Void = { value in
            switch item {
            case .size: state.radius = value
            case .feather: state.feather = value
            case .opacity: state.opacity = value
            default: break
            }
        }
        let read: @MainActor () -> Double = {
            if let path = item.eyePath {
                return (workflow.selectedEye ?? EyeCorrection())[keyPath: path] * item.scale
            }
            guard let path = item.spotPath else { return item.neutral }
            return (workflow.selectedSpot?[keyPath: path] ?? brush()) * item.scale
        }
        // Writes the stored value, without the dial's rounding or range.
        let store: @MainActor (Double) -> Void = { stored in
            guard isCurrent() else { return }
            if let path = item.eyePath {
                if let id { workflow.updateEye(id) { $0[keyPath: path] = stored } }
            } else if let path = item.spotPath {
                setBrush(stored)
                if let id { workflow.updateSpot(id) { $0[keyPath: path] = stored } }
            }
        }
        var value = Self(
            id: "retouch.\(item.rawValue)",
            sourceKey: "\(source.map(String.init(describing:)) ?? "")/\(id?.uuidString ?? "brush")",
            title: item.title, range: item.range, neutral: item.neutral,
            isEnabled: !isEye || eye != nil,
            value: Binding(
                get: read,
                set: { store(min(max($0, item.range.lowerBound), item.range.upperBound) / item.scale) }),
            reset: {
                model.beginPreviewInteraction()
                store(item.neutral / item.scale)
                model.endPreviewInteraction()
            },
            beginInteraction: { if isCurrent() { model.beginPreviewInteraction() } },
            endInteraction: { if isCurrent() { model.endPreviewInteraction() } },
            captureRestore: {
                let brushStart = brush()
                let start: Double? =
                    item.eyePath.flatMap { path in workflow.selectedEye?[keyPath: path] }
                    ?? item.spotPath.flatMap { path in spot.flatMap { _ in workflow.selectedSpot?[keyPath: path] } }
                return {
                    guard isCurrent() else { return }
                    if let start { store(start) }
                    // The selected spot's old value need not be the brush's.
                    if !isEye { setBrush(brushStart) }
                }
            })
        value.unit = item.unit
        value.isSquareRootScale = item == .size
        return value
    }
}

/// The Heal, Clone and Red Eye row, then one dial or value list for the chosen tool. Nudge swaps
/// the values for arrows. The Mac's Dust section will follow the values here.
struct RetouchControls: View {
    enum Layout {
        /// One dial over its item row, with the selection's actions floating over the photo.
        case dial
        /// A value list in a side panel, with the selection's actions under it.
        case list
    }

    let viewModel: AppViewModel
    @Bindable var state: RetouchPanelState
    var layout = Layout.dial
    var offersPencilOnly = false
    var density: AdjustmentDial.Density = .touch

    private var workflow: RetouchWorkflowCoordinator { viewModel.retouchWorkflow }
    private var interaction: RetouchInteractionState { workflow.interactionState }
    private var isEyes: Bool { interaction.editsEyes }
    private var hasSelection: Bool {
        isEyes ? workflow.selectedEye != nil : workflow.selectedSpot != nil
    }

    var body: some View {
        VStack(spacing: layout == .dial ? 4 : 8) {
            toolRow
            if layout == .list, hasSelection { selectionTitle }
            if state.isNudging, !isEyes, workflow.selectedSpot != nil {
                nudgeArrows
            } else {
                values
            }
            if layout == .list {
                if hasSelection {
                    RetouchSelectionActions(viewModel: viewModel, state: state, style: .buttons)
                } else {
                    RetouchHint(viewModel: viewModel, offersPencilOnly: offersPencilOnly)
                }
            }
        }
        // Arrows belong to the spot they were opened for.
        .onChange(of: interaction.selectedSpotID) { state.isNudging = false }
    }

    /// A phone on its side gives the column less than the row's full width, so it draws tighter.
    private var toolRow: some View {
        ViewThatFits(in: .horizontal) {
            toolRow(isCompact: layout == .list)
            toolRow(isCompact: true)
        }
        .padding(.horizontal, layout == .dial ? 4 : 0)
    }

    private func toolRow(isCompact: Bool) -> some View {
        HStack(spacing: isCompact ? 4 : 6) {
            ForEach(RetouchWorkflowCoordinator.Tool.allCases, id: \.self) { tool in
                let isSelected = workflow.tool == tool
                Button {
                    state.isNudging = false
                    workflow.selectTool(tool)
                } label: {
                    Text(tool.rawValue)
                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? Color.black : .primary)
                        .lineLimit(1)
                        .fixedSize()
                        .padding(.horizontal, isCompact ? 8 : 14)
                        .frame(minHeight: 44)
                        .background(
                            isSelected ? KromoraTheme.primaryAccent : Color.secondary.opacity(0.2),
                            in: Capsule())
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier(
                    "retouch-tool-\(tool.rawValue.lowercased().replacingOccurrences(of: " ", with: "-"))")
            }
            Spacer(minLength: 0)
            let isHidden = interaction.overlayPolicy == .never
            Button {
                interaction.overlayPolicy = isHidden ? .auto : .never
            } label: {
                Image(systemName: isHidden ? "eye.slash" : "eye")
                    .frame(width: isCompact ? 32 : 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isHidden ? "Show Circles" : "Hide Circles")
            .accessibilityIdentifier("retouch-circles")
            moreMenu(isCompact: isCompact)
        }
        .padding(.horizontal, isCompact ? 0 : 4)
    }

    private func moreMenu(isCompact: Bool) -> some View {
        Menu {
            Picker(
                "Show Circles",
                selection: Binding(
                    get: { interaction.overlayPolicy }, set: { interaction.overlayPolicy = $0 })
            ) {
                ForEach(RetouchInteractionState.OverlayPolicy.allCases, id: \.self) { policy in
                    Text(policy.title).tag(policy)
                }
            }
            if isEyes {
                Button("Add Eye at Center", systemImage: "plus.circle") { workflow.addEye() }
            }
            if offersPencilOnly {
                Toggle(
                    "Draw with Apple Pencil Only",
                    isOn: Binding(
                        get: { viewModel.settings.pencilOnlyDrawing },
                        set: { viewModel.settings.pencilOnlyDrawing = $0 }))
            }
            Divider()
            Button("Reset All Retouch", systemImage: "arrow.counterclockwise", role: .destructive) {
                state.isNudging = false
                workflow.resetAll()
            }
            .disabled(viewModel.document.retouch == .neutral)
        } label: {
            Image(systemName: "ellipsis")
                .frame(width: isCompact ? 32 : 44, height: 44)
                .contentShape(Rectangle())
        }
        .foregroundStyle(.primary)
        .accessibilityLabel("More Retouch Options")
        .accessibilityIdentifier("retouch-more")
    }

    private var selectionTitle: some View {
        HStack {
            Text(Self.selectionName(in: workflow, document: viewModel.document))
                .font(.headline)
                .accessibilityIdentifier("retouch-selection-title")
            Spacer()
            Button("Done") {
                state.isNudging = false
                interaction.select(nil)
                interaction.selectEye(nil)
            }
            .buttonStyle(.plain)
            .foregroundStyle(KromoraTheme.primaryAccent)
            .frame(minWidth: 44, minHeight: 44)
            .accessibilityIdentifier("retouch-selection-done")
        }
    }

    static func selectionName(
        in workflow: RetouchWorkflowCoordinator, document: EditDocument
    ) -> String {
        let state = workflow.interactionState
        if state.editsEyes {
            let eyes = document.retouch.eyes
            guard let index = eyes.firstIndex(where: { $0.id == state.selectedEyeID }) else {
                return ""
            }
            return "Eye \(index + 1) of \(eyes.count)"
        }
        let spots = document.retouch.spots
        guard let index = spots.firstIndex(where: { $0.id == state.selectedSpotID }) else {
            return ""
        }
        return "Spot \(index + 1) of \(spots.count)"
    }

    private var values: some View {
        let controls = (isEyes ? RetouchValue.eyeValues : RetouchValue.spotValues)
            .map { AdjustmentValue.retouch($0, in: viewModel) }
        let selection = Binding(
            get: { "retouch.\((isEyes ? state.eyeValue : state.spotValue).rawValue)" },
            set: { id in
                guard let item = RetouchValue.allCases.first(where: { "retouch.\($0.rawValue)" == id })
                else { return }
                if isEyes { state.eyeValue = item } else { state.spotValue = item }
            })
        return Group {
            switch layout {
            case .dial:
                EditorAdjustmentControls(
                    controls: controls, selection: selection, density: density,
                    leading: { EmptyView() }, trailing: { EmptyView() })
            case .list:
                EditorValueList(
                    controls: controls, selection: selection, density: density,
                    leading: { EmptyView() }, trailing: { EmptyView() })
            }
        }
    }

    private var nudgeArrows: some View {
        VStack(spacing: 8) {
            Picker("Nudge", selection: $state.nudgeTarget) {
                ForEach(RetouchPanelState.NudgeTarget.allCases, id: \.self) { target in
                    Text(target.rawValue).tag(target)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 220)
            HStack(spacing: 8) {
                arrow("left", -1, 0)
                arrow("up", 0, -1)
                arrow("down", 0, 1)
                arrow("right", 1, 0)
            }
        }
        .padding(.vertical, 4)
    }

    private func arrow(_ direction: String, _ dx: Int, _ dy: Int) -> some View {
        Button {
            switch state.nudgeTarget {
            case .spot: workflow.nudgeSelectedSpot(dx: dx, dy: dy)
            case .source: workflow.nudgeSelectedSource(dx: dx, dy: dy)
            }
        } label: {
            Image(systemName: "arrow.\(direction)")
                .font(.title3)
                .frame(width: 56, height: 44)
                .background(Color.secondary.opacity(0.2), in: RoundedRectangle(cornerRadius: 10))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Move \(state.nudgeTarget.rawValue.lowercased()) \(direction)")
        .accessibilityIdentifier("retouch-nudge-\(direction)")
    }
}

/// What can be done with the selected spot or eye.
struct RetouchSelectionActions: View {
    enum Style {
        /// A bar floating over the photo.
        case bar
        /// Labelled buttons in a panel.
        case buttons
    }

    let viewModel: AppViewModel
    @Bindable var state: RetouchPanelState
    var style = Style.bar

    private var workflow: RetouchWorkflowCoordinator { viewModel.retouchWorkflow }

    var body: some View {
        HStack(spacing: style == .bar ? 2 : 6) {
            if workflow.interactionState.editsEyes {
                if let eye = workflow.selectedEye {
                    kind("Human", .human, selected: eye.kind)
                    kind("Pet", .pet, selected: eye.kind)
                    visibility(isVisible: eye.isVisible)
                    delete("Delete Eye")
                }
            } else if let spot = workflow.selectedSpot {
                action("Next Source", "arrow.triangle.2.circlepath", showsTitle: true) {
                    workflow.nextSource()
                }
                visibility(isVisible: spot.isVisible)
                action(
                    "Nudge", "arrow.up.and.down.and.arrow.left.and.right",
                    isOn: state.isNudging
                ) { state.isNudging.toggle() }
                delete("Delete Spot")
            }
        }
        .padding(style == .bar ? 6 : 0)
        .background {
            if style == .bar { Capsule().fill(.regularMaterial) }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Selection actions")
    }

    private func visibility(isVisible: Bool) -> some View {
        action(
            isVisible ? "Hide" : "Show", isVisible ? "eye" : "eye.slash"
        ) { workflow.toggleSelectedVisibility() }
    }

    private func delete(_ label: String) -> some View {
        action("Delete", "trash", label: label) {
            state.isNudging = false
            workflow.deleteSelectedItem()
        }
    }

    private func kind(_ title: String, _ kind: EyeKind, selected: EyeKind) -> some View {
        let isSelected = kind == selected
        return Button {
            workflow.setEyeKind(kind)
        } label: {
            Text(title)
                .font(.subheadline.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Color.black : .primary)
                .padding(.horizontal, style == .bar ? 14 : 8)
                .frame(maxWidth: style == .buttons ? .infinity : nil, minHeight: 44)
                .background(isSelected ? KromoraTheme.primaryAccent : .clear, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("retouch-eye-\(title.lowercased())")
    }

    private func action(
        _ title: String, _ systemImage: String, showsTitle: Bool = false, label: String? = nil,
        isOn: Bool = false, perform: @escaping () -> Void
    ) -> some View {
        Button(action: perform) {
            Group {
                switch style {
                case .bar:
                    HStack(spacing: 6) {
                        Image(systemName: systemImage)
                        if showsTitle { Text(title).font(.subheadline).fixedSize() }
                    }
                    .padding(.horizontal, showsTitle ? 10 : 0)
                    .frame(minWidth: 44, minHeight: 44)
                case .buttons:
                    VStack(spacing: 4) {
                        Image(systemName: systemImage)
                        Text(title).font(.caption).lineLimit(1).minimumScaleFactor(0.7)
                    }
                    .frame(maxWidth: .infinity, minHeight: 56)
                    .background(Color.secondary.opacity(0.2), in: RoundedRectangle(cornerRadius: 10))
                }
            }
            .foregroundStyle(isOn ? KromoraTheme.primaryAccent : .primary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label ?? title)
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier("retouch-\(title.lowercased().replacingOccurrences(of: " ", with: "-"))")
    }
}

/// Takes the actions' place while nothing is selected.
struct RetouchHint: View {
    let viewModel: AppViewModel
    var offersPencilOnly = false

    var body: some View {
        Text(text)
            .font(.subheadline)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(.regularMaterial, in: Capsule())
            .accessibilityAction(named: Text("Add Eye at Center")) {
                if viewModel.retouchInteractionState.editsEyes {
                    viewModel.retouchWorkflow.addEye()
                }
            }
            .accessibilityIdentifier("retouch-hint")
    }

    private var text: String {
        if viewModel.retouchInteractionState.editsEyes { return "Tap an eye to fix it" }
        return offersPencilOnly && viewModel.settings.pencilOnlyDrawing
            ? "Paint with Apple Pencil over a spot to remove it"
            : "Paint over a spot to remove it"
    }
}
