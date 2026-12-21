import SwiftUI

@main
struct MobileEditorApp: App {
    var body: some Scene {
        WindowGroup { MobileWorkspace() }
    }
}

struct MobileWorkspace: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var workspace = Workspace()
    @SceneStorage("selectedPhoto") private var selectedID = ""
    @SceneStorage("stage") private var stage = ""
    @SceneStorage("category") private var category = "All Photos"
    @SceneStorage("search") private var search = ""
    @State private var restored = false
    @State private var narrowPreview = false

    var body: some View {
        @Bindable var workspace = workspace
        NavigationStack(path: $workspace.path) {
            LibraryScreen(workspace: workspace, narrowPreview: $narrowPreview)
                .navigationDestination(for: Stage.self) { stage in
                    PhotoScreen(
                        workspace: workspace, editing: stage == .edit, narrowPreview: $narrowPreview
                    )
                }
        }
        .task {
            guard !restored else { return }
            if !ProcessInfo.processInfo.arguments.contains("-fresh-workspace") {
                workspace.restore(id: selectedID, stage: stage, category: category, search: search)
            }
            restored = true
        }
        .onChange(of: workspace.selectedID) { _, value in selectedID = value }
        .onChange(of: workspace.path) { _, value in
            workspace.finishExposure()
            selectedID = workspace.selectedID
            stage = value.last?.rawValue ?? ""
        }
        .onChange(of: workspace.filter) { _, value in category = value.rawValue }
        .onChange(of: workspace.query) { _, value in search = value }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { workspace.finishExposure() }
        }
    }
}

struct AdaptiveWidth: ViewModifier {
    var narrow: Bool
    func body(content: Content) -> some View {
        content.frame(maxWidth: narrow ? 390 : .infinity)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct PreviewResizeButton: View {
    @Binding var narrow: Bool
    var body: some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            Button {
                narrow.toggle()
            } label: {
                Label(
                    narrow ? "Roomy preview" : "Narrow preview",
                    systemImage: "rectangle.compress.horizontal")
            }
            .accessibilityIdentifier("resizePreview")
        }
    }
}

struct LibraryScreen: View {
    @Bindable var workspace: Workspace
    @Binding var narrowPreview: Bool
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        GeometryReader { geometry in
            if geometry.size.width >= 760 && !textSize.isAccessibilitySize {
                HStack(spacing: 0) {
                    List {
                        Section("Library") {
                            ForEach(SamplePhoto.Category.allCases) { category in
                                Button {
                                    workspace.filter = category
                                } label: {
                                    Label(
                                        category.rawValue,
                                        systemImage: workspace.filter == category
                                            ? "checkmark.circle.fill" : "folder")
                                }
                                .accessibilityAddTraits(
                                    workspace.filter == category ? .isSelected : [])
                            }
                        }
                    }
                    .listStyle(.sidebar)
                    .frame(width: 220)
                    Divider()
                    grid
                }
            } else {
                VStack(spacing: 0) {
                    Picker("Filter", selection: $workspace.filter) {
                        ForEach(SamplePhoto.Category.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("libraryFilter")
                    .frame(minHeight: 44)
                    grid
                }
            }
        }
        .modifier(AdaptiveWidth(narrow: narrowPreview))
        .navigationTitle("Library")
        .searchable(text: $workspace.query, prompt: "Search photos")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { PreviewResizeButton(narrow: $narrowPreview) }
        }
    }

    private var grid: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("\(workspace.filtered.count) photos")
                        .font(.subheadline).foregroundStyle(.secondary)
                    LazyVGrid(
                        columns: [
                            GridItem(
                                .adaptive(minimum: textSize.isAccessibilitySize ? 200 : 145),
                                spacing: 12)
                        ], spacing: 16
                    ) {
                        ForEach(workspace.filtered) { photo in
                            Button {
                                workspace.open(photo)
                            } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    Image(uiImage: photo.image)
                                        .resizable().scaledToFill()
                                        .frame(height: 120).frame(maxWidth: .infinity)
                                        .clipped()
                                        .clipShape(.rect(cornerRadius: 8))
                                        .overlay(alignment: .topTrailing) {
                                            if workspace.gridAnchor == photo.id {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .padding(8).foregroundStyle(.white, .blue)
                                            }
                                        }
                                    Text(photo.title).font(.subheadline).foregroundStyle(.primary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            .buttonStyle(.plain)
                            .hoverEffect(.highlight)
                            .id(photo.id)
                            .accessibilityLabel(photo.title)
                            .accessibilityAddTraits(
                                workspace.gridAnchor == photo.id ? .isSelected : []
                            )
                            .accessibilityIdentifier(photo.id)
                        }
                    }
                }
                .padding()
            }
            .onAppear {
                if let anchor = workspace.gridAnchor { proxy.scrollTo(anchor, anchor: .center) }
            }
        }
    }
}

struct PhotoScreen: View {
    @Bindable var workspace: Workspace
    var editing: Bool
    @Binding var narrowPreview: Bool
    @Environment(\.dynamicTypeSize) private var textSize
    @State private var numericEntry = false
    @FocusState private var reviewCanvasFocused: Bool

    var body: some View {
        GeometryReader { geometry in
            let roomy =
                geometry.size.width >= 760 && geometry.size.height >= 420
                && !textSize.isAccessibilitySize
            let landscape =
                geometry.size.width >= 620 && geometry.size.width > geometry.size.height * 1.5
            if editing && workspace.inspectorVisible && (roomy || landscape) {
                HStack(spacing: 0) {
                    canvas
                    Divider()
                    inspector.frame(width: roomy ? 310 : min(300, geometry.size.width * 0.43))
                }
            } else {
                VStack(spacing: 0) {
                    canvas
                        .frame(minHeight: 100)
                        .layoutPriority(1)
                    if editing && workspace.inspectorVisible {
                        inspector.frame(height: inspectorHeight(in: geometry.size.height))
                    } else if !editing {
                        reviewActions
                    }
                }
            }
        }
        .modifier(AdaptiveWidth(narrow: narrowPreview))
        .navigationTitle(workspace.photo.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if editing {
                    Button("Undo", systemImage: "arrow.uturn.backward", action: workspace.undo)
                        .keyboardShortcut("z").disabled(!workspace.canUndo || numericEntry)
                    Button("Redo", systemImage: "arrow.uturn.forward", action: workspace.redo)
                        .keyboardShortcut("z", modifiers: [.command, .shift]).disabled(
                            !workspace.canRedo || numericEntry)
                    Button(
                        workspace.inspectorVisible ? "Hide controls" : "Show controls",
                        systemImage: "slider.horizontal.3"
                    ) {
                        workspace.inspectorVisible.toggle()
                    }
                    .accessibilityIdentifier("inspectorToggle")
                } else {
                    Button("Edit") { workspace.path.append(.edit) }
                        .keyboardShortcut("e", modifiers: [])
                        .accessibilityIdentifier("edit")
                }
                Menu {
                    Picker("Compare", selection: $workspace.compare) {
                        ForEach(CompareMode.allCases) { Text($0.rawValue).tag($0) }
                    }
                    PreviewResizeButton(narrow: $narrowPreview)
                } label: {
                    Label("Compare and layout", systemImage: "ellipsis.circle")
                }
                .disabled(numericEntry)
                .accessibilityIdentifier("photoMenu")
            }
        }
        .sheet(isPresented: $numericEntry) { NumericExposureSheet(workspace: workspace) }
        .onAppear { reviewCanvasFocused = !editing }
        .onChange(of: workspace.tool) { _, _ in workspace.finishExposure() }
    }

    private func inspectorHeight(in height: CGFloat) -> CGFloat {
        if textSize.isAccessibilitySize { return max(100, height * 0.58) }
        let preferred: CGFloat = workspace.tool == .mask ? 275 : 205
        return max(100, min(preferred, height * 0.48))
    }

    private var canvas: some View {
        VStack(spacing: 0) {
            CanvasSurface(workspace: workspace, editing: editing)
                .accessibilityIdentifier("photoCanvas")
                .focusable(!editing)
                .focused($reviewCanvasFocused)
                .onKeyPress(keys: [.leftArrow, .rightArrow]) { press in
                    guard !editing, press.modifiers.isEmpty else { return .ignored }
                    workspace.move(press.key == .leftArrow ? -1 : 1)
                    return .handled
                }
            HStack(spacing: 4) {
                Button {
                    workspace.viewport =
                        workspace.viewport.zoom == 1 ? Viewport(zoom: 2) : Viewport()
                } label: {
                    Label(
                        workspace.viewport.zoom == 1 ? "Inspect" : "Fit",
                        systemImage: "magnifyingglass"
                    )
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityIdentifier("zoom")
                if !textSize.isAccessibilitySize {
                    Text("\(Int(workspace.viewport.zoom * 100))%")
                        .font(.caption).monospacedDigit()
                }
                Spacer(minLength: 4)
                if workspace.compare != .sideBySide && !textSize.isAccessibilitySize {
                    Text(workspace.compare.rawValue).font(.caption)
                }
                Button {
                    workspace.compare = workspace.compare == .original ? .edited : .original
                } label: {
                    Image(systemName: "rectangle.on.rectangle")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(
                    workspace.compare == .original ? "Show edited" : "Show original"
                )
                .accessibilityIdentifier("compare")
                .keyboardShortcut("\\", modifiers: .command)
                .disabled(workspace.compare == .sideBySide || numericEntry)
                Button {
                    workspace.compare = workspace.compare == .sideBySide ? .edited : .sideBySide
                } label: {
                    Image(systemName: "rectangle.split.2x1")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(
                    workspace.compare == .sideBySide ? "Single photo" : "Side by side"
                )
                .accessibilityValue(workspace.compare.rawValue)
                .accessibilityIdentifier("compareSideBySide")
                .keyboardShortcut("v", modifiers: [])
                .disabled(numericEntry)
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 8)
        }
        .background(Color(uiColor: .secondarySystemBackground))
    }

    private var reviewActions: some View {
        HStack {
            Button {
                workspace.move(-1)
            } label: {
                Label("Previous photo", systemImage: "chevron.left")
                    .frame(minWidth: 44, minHeight: 44)
            }
            .disabled(!workspace.canMove(-1))
            .keyboardShortcut(.leftArrow, modifiers: [])
            .accessibilityIdentifier("previous")
            Spacer()
            Text("Review").font(.subheadline)
            Spacer()
            Button {
                workspace.move(1)
            } label: {
                Label("Next photo", systemImage: "chevron.right")
                    .frame(minWidth: 44, minHeight: 44)
            }
            .disabled(!workspace.canMove(1))
            .keyboardShortcut(.rightArrow, modifiers: [])
            .accessibilityIdentifier("next")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .padding(.horizontal, 16)
        .frame(minHeight: 44)
    }

    private var inspector: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if textSize.isAccessibilitySize {
                    toolPicker.pickerStyle(.menu)
                } else {
                    toolPicker.pickerStyle(.segmented)
                }
                if workspace.tool == .light {
                    exposureControls
                } else {
                    Text("Brush").font(.headline)
                    Picker("Drawing input", selection: $workspace.drawingInput) {
                        ForEach(DrawingInput.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("drawingInput")
                    Text(
                        workspace.drawingInput == .pencil
                            ? "Pencil paints. One finger pans; pinch to zoom."
                            : "One finger or Pencil paints. Two fingers navigate."
                    )
                    .font(.subheadline).foregroundStyle(.secondary)
                    let count = workspace.edit.strokes.count
                    Text(count == 1 ? "1 stroke" : "\(count) strokes")
                        .accessibilityIdentifier("strokeCount")
                    if workspace.compare != .edited {
                        Text("Switch to Edited to paint.").font(.subheadline)
                    }
                    Button("Add center sample", systemImage: "plus.circle") {
                        workspace.addStroke(Stroke(points: [CGPoint(x: 0.5, y: 0.5)]))
                    }
                    .frame(minHeight: 44)
                    .disabled(workspace.compare != .edited)
                    .accessibilityHint("Adds one brush sample without using a drawing gesture.")
                }
            }
            .padding()
        }
        .background(Color(uiColor: .systemBackground))
    }

    private var toolPicker: some View {
        Picker("Tool", selection: $workspace.tool) {
            ForEach(EditTool.allCases) { Label($0.rawValue, systemImage: $0.symbol).tag($0) }
        }
        .accessibilityIdentifier("tool")
    }

    private var exposureControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text("Exposure").font(.headline)
                    Spacer()
                    valueButton
                }
                VStack(alignment: .leading) {
                    Text("Exposure").font(.headline)
                    valueButton
                }
            }
            Slider(
                value: Binding(get: { workspace.edit.exposure }, set: workspace.setExposure),
                in: SampleEdit.exposureRange, step: SampleEdit.exposureStep,
                onEditingChanged: { $0 ? workspace.startExposure() : workspace.finishExposure() }
            ) {
                Text("Exposure")
            }
            .accessibilityValue(
                workspace.edit.exposure.formatted(.number.precision(.fractionLength(2))) + " EV"
            )
            .accessibilityIdentifier("exposureSlider")
            ViewThatFits(in: .horizontal) {
                HStack {
                    decrement
                    Spacer()
                    reset
                    Spacer()
                    increment
                }
                VStack(alignment: .leading) {
                    decrement
                    reset
                    increment
                }
            }
        }
    }

    private var valueButton: some View {
        Button {
            workspace.finishExposure()
            numericEntry = true
        } label: {
            Text(workspace.edit.exposure.formatted(.number.precision(.fractionLength(2))) + " EV")
                .monospacedDigit()
        }
        .frame(minHeight: 44)
        .accessibilityLabel("Enter exposure")
        .accessibilityValue(
            workspace.edit.exposure.formatted(.number.precision(.fractionLength(2))) + " EV"
        )
        .accessibilityIdentifier("enterExposure")
    }

    private var decrement: some View {
        Button {
            workspace.setExposure(workspace.edit.exposure - 0.01)
        } label: {
            Label("Decrease", systemImage: "minus.circle")
                .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityIdentifier("decreaseExposure")
    }
    private var increment: some View {
        Button {
            workspace.setExposure(workspace.edit.exposure + 0.01)
        } label: {
            Label("Increase", systemImage: "plus.circle")
                .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityIdentifier("increaseExposure")
    }
    private var reset: some View {
        Button {
            workspace.setExposure(0)
        } label: {
            Text("Reset").frame(minHeight: 44)
        }
    }
}

struct NumericExposureSheet: View {
    let workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @FocusState private var focused: Bool

    private var value: Double? {
        try? Double(draft, format: .number)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("Exposure (EV)", text: $draft)
                    .keyboardType(.numbersAndPunctuation)
                    .focused($focused)
                    .accessibilityIdentifier("numericExposure")
                Text("−5.00 to +5.00 EV, in 0.01 EV steps.")
            }
            .navigationTitle("Exposure")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Apply") {
                        if let value {
                            workspace.setExposure(value)
                            dismiss()
                        }
                    }
                    .disabled(value.map { !SampleEdit.exposureRange.contains($0) } ?? true)
                }
            }
        }
        .onAppear {
            draft = workspace.edit.exposure.formatted(.number.precision(.fractionLength(2)))
            focused = true
        }
    }
}
