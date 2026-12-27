import SwiftUI

/// Value editor for retouch recipes. Geometry stays in source-normalized coordinates so the
/// recipes remain attached to the photograph through crop, rotation and perspective changes.
struct RetouchInspectorView: View {
    let viewModel: AppViewModel
    @State private var selectedEyeID: UUID?
    @State private var eyeKind: EyeKind = .human
    @State private var spotsExpanded = true
    @State private var dustExpanded = false
    @State private var eyesExpanded = false
    @Bindable private var interaction: RetouchInteractionState

    init(viewModel: AppViewModel) {
        self.viewModel = viewModel
        _interaction = Bindable(wrappedValue: viewModel.retouchInteractionState)
    }

    private static var emptySpotsHint: String {
        #if os(macOS)
            "Paint on the photo to add a spot. Press Q to arm the brush."
        #else
            "Tap Brush, then paint on the photo to add a spot."
        #endif
    }

    var body: some View {
        InspectorScrollingContent {
            VStack(alignment: .leading, spacing: InspectorStyle.contentSpacing) {
                HStack {
                    Text("Heal").font(InspectorStyle.panelTitle).accessibilityAddTraits(.isHeader)
                    Spacer()
                    #if os(iOS)
                        Button {
                            viewModel.retouchWorkflow.setArmed(!interaction.isArmed)
                        } label: {
                            Label(
                                interaction.isArmed ? "Done" : "Brush",
                                systemImage: interaction.isArmed
                                    ? "checkmark" : "paintbrush.pointed")
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("mobile-retouch-brush")
                    #endif
                    ResetIconButton(
                        "Reset All Heal controls", disabled: viewModel.document.retouch.isIdentity
                    ) {
                        viewModel.updateDocument { $0.retouch = .neutral }
                        interaction.select(nil)
                    }
                }
                InspectorDisclosure("Spots", isExpanded: $spotsExpanded) {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("Method", selection: $interaction.mode) {
                            Text("Heal").tag(RetouchMode.heal)
                            Text("Clone").tag(RetouchMode.clone)
                        }
                        .pickerStyle(.segmented)
                        HStack {
                            Text("\(viewModel.document.retouch.spots.count) spots")
                            Spacer()
                            Picker("Overlay", selection: $interaction.overlayPolicy) {
                                ForEach(RetouchInteractionState.OverlayPolicy.allCases, id: \.self)
                                { policy in
                                    Text(policy.title).tag(policy)
                                }
                            }
                            .labelsHidden()
                            .neutralMenu()
                            .frame(width: 115)
                        }
                        if !viewModel.document.retouch.spots.isEmpty {
                            spotMenu
                        }
                        slider(
                            "Size", value: spotRadiusBinding, range: 0.0005...0.25, format: "%.3f")
                        slider(
                            "Feather", value: featherBinding, range: 0...1, format: "%.0f%%",
                            scale: 100)
                        slider(
                            "Opacity", value: opacityBinding, range: 0...1, format: "%.0f%%",
                            scale: 100)
                        if let spot = selectedSpot {
                            Toggle("Visible", isOn: spotBinding(\.isVisible))
                            nudgeRow("Move spot") { dx, dy in
                                viewModel.retouchWorkflow.nudgeSelectedSpot(dx: dx, dy: dy)
                            }
                            nudgeRow("Move source") { dx, dy in
                                viewModel.retouchWorkflow.nudgeSelectedSource(dx: dx, dy: dy)
                            }
                            Button("Next Source") { viewModel.retouchWorkflow.nextSource() }
                                .neutralActionButton()
                                .help("Use the next automatic source candidate for this spot")
                            Button("Delete Spot", role: .destructive) {
                                removeSpot(spot.wrappedValue.id)
                            }
                            .neutralActionButton()
                            Text(
                                "Drag the pin to move it and its source ring to choose a source. "
                                    + "The arrows make the same moves from the keyboard or VoiceOver."
                            )
                            .font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text(
                                viewModel.document.retouch.spots.isEmpty
                                    ? Self.emptySpotsHint
                                    : "Choose a spot above or on the photo to edit it."
                            )
                            .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.top, InspectorStyle.sectionContentInset)
                }
                #if os(macOS)
                    InspectorDisclosure("Dust", isExpanded: $dustExpanded) {
                        VStack(alignment: .leading, spacing: 8) {
                            Toggle(
                                "A · Visualize Spots",
                                isOn: Binding(
                                    get: { interaction.visualizationEnabled },
                                    set: { _ in viewModel.toggleRetouchVisualization() }
                                ))
                            slider(
                                "Threshold",
                                value: Binding(
                                    get: { interaction.visualizationThreshold },
                                    set: { viewModel.setRetouchVisualizationThreshold($0) }
                                ), range: 0.005...0.12, format: "%.3f")
                            Button("Detect Dust") { viewModel.detectRetouchDust() }
                                .neutralActionButton()
                                .disabled(viewModel.previewSurface.image == nil)
                            if !interaction.dustSuggestions.isEmpty {
                                HStack {
                                    Text("\(interaction.dustSuggestions.count) suggestions").font(
                                        .caption)
                                    Spacer()
                                    Button("Accept All") {
                                        viewModel.retouchWorkflow.acceptAllDustSuggestions()
                                    }
                                    .neutralActionButton()
                                    Button("Dismiss") {
                                        viewModel.retouchWorkflow.dismissAllDustSuggestions()
                                    }
                                    .neutralActionButton()
                                }
                                ForEach(interaction.dustSuggestions.prefix(12)) { suggestion in
                                    HStack(spacing: 5) {
                                        Text(String(format: "%.0f%%", suggestion.confidence * 100))
                                            .font(.caption2)
                                        Spacer()
                                        Button("Accept") {
                                            viewModel.retouchWorkflow.acceptDustSuggestion(
                                                suggestion.id)
                                        }
                                        .neutralActionButton()
                                        Button("×") {
                                            viewModel.retouchWorkflow.dismissDustSuggestion(
                                                suggestion.id)
                                        }
                                        .buttonStyle(.plain).help("Dismiss suggestion")
                                    }
                                }
                                Text(
                                    "Drag a dashed pin to move it or its ring to resize it before accepting."
                                )
                                .font(.caption2).foregroundStyle(.secondary)
                            } else {
                                Text(
                                    "Visualization changes only the canvas overlay. Detect Dust adds editable suggestions; the brush remains available for missed spots."
                                )
                                .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.top, InspectorStyle.sectionContentInset)
                    }
                #endif
                InspectorDisclosure("Red-Eye / Pet-Eye", isExpanded: $eyesExpanded) {
                    VStack(alignment: .leading, spacing: 10) {
                        Picker("Eye type", selection: $eyeKind) {
                            Text("Human").tag(EyeKind.human)
                            Text("Pet").tag(EyeKind.pet)
                        }
                        .pickerStyle(.segmented)
                        HStack {
                            Button {
                                addEye()
                            } label: {
                                Label("Add Eye", systemImage: "plus.circle")
                            }
                            .neutralActionButton()
                            Spacer()
                            Button {
                                selectEye(-1)
                            } label: {
                                Image(systemName: "chevron.left")
                            }
                            .neutralActionButton()
                            .disabled(viewModel.document.retouch.eyes.isEmpty)
                            .help("Previous eye")
                            Button {
                                selectEye(1)
                            } label: {
                                Image(systemName: "chevron.right")
                            }
                            .neutralActionButton()
                            .disabled(viewModel.document.retouch.eyes.isEmpty)
                            .help("Next eye")
                        }
                        if let eye = selectedEye {
                            Toggle("Visible", isOn: eyeBinding(\.isVisible))
                            eyeCoordinate("Center X", axis: .x)
                            eyeCoordinate("Center Y", axis: .y)
                            slider(
                                "Width", value: eyeBinding(\.radiusX), range: 0.001...0.1,
                                format: "%.3f")
                            slider(
                                "Height", value: eyeBinding(\.radiusY), range: 0.001...0.1,
                                format: "%.3f")
                            slider(
                                "Pupil size", value: eyeBinding(\.pupilSize), range: 0...100,
                                format: "%.0f%%")
                            slider(
                                "Darkening", value: eyeBinding(\.darken), range: 0...100,
                                format: "%.0f%%")
                            Button("Delete Eye", role: .destructive) {
                                removeEye(eye.wrappedValue.id)
                            }
                            .neutralActionButton()
                        } else {
                            Text("Add an eye correction and tune pupil size and darkening.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.top, InspectorStyle.sectionContentInset)
                }
                Text(
                    "Coordinates use the uncropped source image. Use 1:1 zoom when placing fine corrections."
                )
                .font(.caption2).foregroundStyle(.secondary)
            }
            .padding(InspectorStyle.contentInset)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Retouch tools")
        .onChange(of: viewModel.document.retouch.eyes) { _, eyes in
            if !eyes.contains(where: { $0.id == selectedEyeID }) { selectedEyeID = eyes.last?.id }
        }
    }

    /// The canvas and this inspector share one selection, so the spot menu, the arrows and Delete
    /// always act on the spot the canvas highlights.
    private var selectedSpot: Binding<RetouchSpot>? {
        guard let id = interaction.selectedSpotID,
            let index = viewModel.document.retouch.spots.firstIndex(where: { $0.id == id })
        else { return nil }
        return Binding(
            get: { viewModel.document.retouch.spots[index] },
            set: { value in
                viewModel.updateDocument { $0.retouch.spots[index] = value }
            })
    }

    private var selectedEye: Binding<EyeCorrection>? {
        guard let selectedEyeID,
            let index = viewModel.document.retouch.eyes.firstIndex(where: { $0.id == selectedEyeID }
            )
        else { return nil }
        return Binding(
            get: { viewModel.document.retouch.eyes[index] },
            set: { value in
                viewModel.updateDocument { $0.retouch.eyes[index] = value }
            })
    }

    private func spotBinding<Value>(_ keyPath: WritableKeyPath<RetouchSpot, Value>) -> Binding<
        Value
    > {
        Binding(
            get: {
                selectedSpot?.wrappedValue[keyPath: keyPath] ?? RetouchSpot()[keyPath: keyPath]
            },
            set: { value in
                if var spot = selectedSpot?.wrappedValue {
                    spot[keyPath: keyPath] = value
                    selectedSpot?.wrappedValue = spot
                }
            })
    }

    private func eyeBinding<Value>(_ keyPath: WritableKeyPath<EyeCorrection, Value>) -> Binding<
        Value
    > {
        Binding(
            get: {
                selectedEye?.wrappedValue[keyPath: keyPath] ?? EyeCorrection()[keyPath: keyPath]
            },
            set: { value in
                if var eye = selectedEye?.wrappedValue {
                    eye[keyPath: keyPath] = value
                    selectedEye?.wrappedValue = eye
                }
            })
    }

    private enum Axis { case x, y }

    private func eyeCoordinate(_ title: String, axis: Axis) -> some View {
        slider(
            title,
            value: Binding(
                get: {
                    guard let center = selectedEye?.wrappedValue.center else { return 0.5 }
                    return Double(axis == .x ? center.x : center.y)
                },
                set: { value in
                    guard var eye = selectedEye?.wrappedValue else { return }
                    if axis == .x { eye.center.x = value } else { eye.center.y = value }
                    selectedEye?.wrappedValue = eye
                }), range: 0...1, format: "%.2f")
    }

    private var featherBinding: Binding<Double> {
        Binding(
            get: { selectedSpot?.wrappedValue.feather ?? interaction.feather },
            set: { value in
                interaction.feather = value
                guard var spot = selectedSpot?.wrappedValue else { return }
                spot.feather = value
                selectedSpot?.wrappedValue = spot
            })
    }

    private var opacityBinding: Binding<Double> {
        Binding(
            get: { selectedSpot?.wrappedValue.opacity ?? interaction.opacity },
            set: { value in
                interaction.opacity = value
                guard var spot = selectedSpot?.wrappedValue else { return }
                spot.opacity = value
                selectedSpot?.wrappedValue = spot
            })
    }

    private func slider(
        _ title: String, value: Binding<Double>, range: ClosedRange<Double>,
        format: String, scale: Double = 1
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: format, value.wrappedValue * scale)).monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .font(InspectorStyle.fieldLabel)
            Slider(value: value, in: range)
                .accessibilityLabel(title)
                .accessibilityValue(String(format: format, value.wrappedValue * scale))
        }
    }

    private var spotRadiusBinding: Binding<Double> {
        Binding(
            get: { selectedSpot?.wrappedValue.region.radius ?? interaction.radius },
            set: { value in
                interaction.radius = value
                guard var spot = selectedSpot?.wrappedValue else { return }
                spot.region.radius = value
                selectedSpot?.wrappedValue = spot
            })
    }

    /// Every spot by name, so one can be selected without the pointer. A canvas drag selects it too.
    private var spotMenu: some View {
        HStack {
            Text("Spot").font(InspectorStyle.fieldLabel)
            Spacer()
            Picker("Selected spot", selection: selectedSpotBinding) {
                Text("None").tag(UUID?.none)
                let spots = viewModel.document.retouch.spots
                ForEach(Array(spots.enumerated()), id: \.element.id) { index, spot in
                    Text(spotTitle(spot, number: index + 1)).tag(UUID?.some(spot.id))
                }
            }
            .labelsHidden()
            .neutralMenu()
            .frame(width: 150)
        }
    }

    private var selectedSpotBinding: Binding<UUID?> {
        Binding(get: { interaction.selectedSpotID }, set: { interaction.select($0) })
    }

    private func spotTitle(_ spot: RetouchSpot, number: Int) -> String {
        let method = spot.mode == .clone ? "Clone" : "Heal"
        let hidden = spot.isVisible ? "" : " · Hidden"
        return "Spot \(number) · \(method)\(hidden)"
    }

    /// A row of four arrow buttons, each moving the selected target by one step.
    private func nudgeRow(_ subject: String, move: @escaping (Int, Int) -> Void) -> some View {
        HStack(spacing: 6) {
            Text(subject).font(InspectorStyle.fieldLabel)
            Spacer()
            nudgeButton("chevron.left", "left", subject) { move(-1, 0) }
            nudgeButton("chevron.up", "up", subject) { move(0, -1) }
            nudgeButton("chevron.down", "down", subject) { move(0, 1) }
            nudgeButton("chevron.right", "right", subject) { move(1, 0) }
        }
    }

    private func nudgeButton(
        _ systemImage: String, _ direction: String, _ subject: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) { Image(systemName: systemImage) }
            .neutralActionButton()
            .help("\(subject) \(direction)")
            .accessibilityLabel("\(subject) \(direction)")
    }

    private func addEye() {
        let eye = EyeCorrection(kind: eyeKind)
        viewModel.updateDocument { $0.retouch.eyes.append(eye) }
        selectedEyeID = eye.id
    }

    private func removeSpot(_ id: UUID) { viewModel.retouchWorkflow.deleteSpot(id) }
    private func removeEye(_ id: UUID) {
        viewModel.updateDocument { $0.retouch.eyes.removeAll { $0.id == id } }
    }

    private func selectEye(_ step: Int) {
        let values = viewModel.document.retouch.eyes
        guard !values.isEmpty else { return }
        let index = values.firstIndex(where: { $0.id == selectedEyeID }) ?? 0
        selectedEyeID = values[(index + step + values.count) % values.count].id
    }
}
