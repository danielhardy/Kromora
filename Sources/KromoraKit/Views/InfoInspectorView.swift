#if os(macOS)
import MapKit
import SwiftUI

/// Docked inspector pane: a pinned histogram above the selected editor surface.
/// Toggled from the toolbar (and ⌘I).
struct InfoInspectorView: View {
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    let viewModel: AppViewModel
    let inspectorState: AppViewModel.InspectorState
    @Bindable private var canvasState: CanvasInteractionState

    init(viewModel: AppViewModel, inspectorState: AppViewModel.InspectorState) {
        self.viewModel = viewModel
        self.inspectorState = inspectorState
        _canvasState = Bindable(wrappedValue: viewModel.canvasState)
    }

    var body: some View {
        let _ = RenderDiagnostics.noteInspectorBody()
        return FitsProposedWidth {
            // The editor inspector is a sheet over the crop panel: entering crop slides it off to
            // the trailing edge to reveal the crop controls, and leaving slides it back over them.
            // Nothing is pushed. The crop panel stays mounted underneath until the editor has
            // covered it again, so the reveal never exposes an empty column.
            ZStack(alignment: .top) {
                if !canvasState.isCropToolActive {
                    VStack(spacing: 0) {
                        if Self.shouldShowEmptyState(
                            sourceImageAvailable: viewModel.sourceImage != nil,
                            histogramAvailable: viewModel.info.histogram != nil,
                            isNavigationLoading: viewModel.isNavigationLoading
                        ) {
                            // No image, no tabs. Both halves describe *a picture*: with nothing open, the switcher
                            // offers a trip to Develop to be told "this image is already rendered" about an image
                            // that does not exist. The empty state alone is the honest answer.
                            emptyState
                                .transition(.opacity)
                        } else {
                            histogramSection

                            tabSwitcher

                            Divider()

                            Group {
                                switch inspectorState.tab.content {
                                case .info:
                                    infoContent
                                case .light:
                                    LightInspectorView(viewModel: viewModel)
                                case .develop:
                                    DevelopInspectorView(viewModel: viewModel)
                                case .color:
                                    ColorInspectorView(viewModel: viewModel)
                                case .effects:
                                    EffectsInspectorView(viewModel: viewModel)
                                case .look:
                                    LookInspectorView(viewModel: viewModel)
                                case .masking:
                                    MaskingWorkspace(viewModel: viewModel)
                                case .retouch:
                                    RetouchInspectorView(viewModel: viewModel)
                                }
                            }
                            .frame(maxHeight: .infinity, alignment: .top)
                            .transition(inspectorTransition(edge: .leading))
                            // A source switch can briefly leave neither pixels nor a histogram to show.
                            // Keep the editor controls mounted until the replacement frame is presented,
                            // and let their values settle onto the new document.
                            .environment(
                                \.sliderSourceAnimation,
                                SliderSourceAnimation(
                                    assetID: viewModel.maskingAssetID,
                                    isEnabled: !accessibilityReduceMotion,
                                    isAwaitingDocument: viewModel.isInspectorSourceDocumentPending
                                )
                            )
                            .animation(inspectorAnimation, value: viewModel.maskingAssetID)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .background(KromoraTheme.inspectorChrome)
                    .transition(editorSheetTransition)
                    .zIndex(1)
                }

                if canvasState.isCropToolActive {
                    CropInspectorView(
                        aspectRatio: canvasState.cropAspectRatio,
                        orientation: canvasState.cropOrientation,
                        imageSize: viewModel.cropSourceSize,
                        straightenAngle: canvasState.cropStraightenAngle,
                        flipHorizontal: canvasState.cropFlipHorizontal,
                        flipVertical: canvasState.cropFlipVertical,
                        verticalPerspective: canvasState.cropVerticalPerspective,
                        horizontalPerspective: canvasState.cropHorizontalPerspective,
                        onRotateCounterClockwise: viewModel.rotateCounterClockwise,
                        onRotateClockwise: viewModel.rotateClockwise,
                        onBeginInteraction: viewModel.beginPreviewInteraction,
                        onEndInteraction: viewModel.endPreviewInteraction,
                        onStraightenChange: viewModel.setCropStraightenAngle,
                        onFlipHorizontal: { viewModel.toggleCropFlip(horizontal: true) },
                        onFlipVertical: { viewModel.toggleCropFlip(horizontal: false) },
                        onVerticalPerspectiveChange: viewModel.setCropVerticalPerspective,
                        onHorizontalPerspectiveChange: viewModel.setCropHorizontalPerspective,
                        onResetStraighten: { viewModel.setCropStraightenAngle(0) },
                        onResetVerticalPerspective: { viewModel.setCropVerticalPerspective(0) },
                        onResetHorizontalPerspective: { viewModel.setCropHorizontalPerspective(0) },
                        onAspectRatioChange: viewModel.selectCropAspectRatio,
                        onReset: viewModel.resetCrop,
                        onCancel: viewModel.cancelCrop
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .background(KromoraTheme.inspectorChrome)
                    .transition(cropPanelUnderEditorTransition)
                }
            }
            .clipped()
        }
        .frame(minWidth: 240, idealWidth: 280, maxWidth: 360, alignment: .topLeading)
        // Light matches the toolbar. Dark stays the sidebar step. Follows the window
        // appearance, including Always dark mode.
        .background(KromoraTheme.inspectorChrome)
        .animation(inspectorAnimation, value: canvasState.isCropToolActive)
        .toolbar {
            // The toggle stays at the trailing edge while the column moves. The pin is not
            // cleared when closing starts: that jump would move the button. The photo
            // toolbar slides to it, and the pin drops only after that motion finishes.
            if !canvasState.isCropToolActive {
                if sidebarAnchoredToTrailingEdge {
                    ToolbarSpacer(.flexible)
                }
                ToolbarItem(placement: .primaryAction) {
                    EditorSidebarToolbarButton(
                        isPresented: inspectorState.isPresented,
                        isEnabled: viewModel.sourceImage != nil,
                        action: { viewModel.toggleInspector() }
                    )
                }
            }
        }
        .onChange(of: inspectorState.isPresented, initial: true) { _, presented in
            syncSidebarAnchor(presented: presented)
        }
    }

    nonisolated static func shouldShowEmptyState(
        sourceImageAvailable: Bool,
        histogramAvailable: Bool,
        isNavigationLoading: Bool
    ) -> Bool {
        !sourceImageAvailable && !histogramAvailable && !isNavigationLoading
    }

    private var inspectorAnimation: Animation? {
        accessibilityReduceMotion ? nil : .easeInOut(duration: 0.3)
    }

    /// The editor inspector slides off and back as a solid sheet, with no fade.
    private var editorSheetTransition: AnyTransition {
        accessibilityReduceMotion ? .opacity : .move(edge: .trailing)
    }

    /// The crop panel appears instantly (it is revealed by the editor sliding away) and, when
    /// crop ends, stays mounted for the slide so the returning editor covers it rather than an
    /// empty column.
    private var cropPanelUnderEditorTransition: AnyTransition {
        guard !accessibilityReduceMotion else { return .opacity }
        return .asymmetric(
            insertion: .identity,
            removal: .opacity.animation(.linear(duration: 0.01).delay(0.3))
        )
    }

    private func inspectorTransition(edge: Edge) -> AnyTransition {
        accessibilityReduceMotion
            ? .opacity
            : .move(edge: edge).combined(with: .opacity)
    }

    private var tabSwitcher: some View {
        Picker("Inspector view", selection: Binding(
            get: { inspectorState.tab },
            set: { viewModel.inspectorTab = $0 }
        )) {
            ForEach(viewModel.availableInspectorTabs, id: \.self) { tab in
                Label(tab.title, systemImage: tab.iconName)
                    // Keep the full title in the semantic label while showing only the compact
                    // symbol in the segmented control.
                    .labelStyle(.iconOnly)
                    .accessibilityLabel(tab.title)
                    .accessibilityHint(tab.purpose)
                    .accessibilityValue(inspectorState.tab == tab ? "Selected" : "Not selected")
                    .help(tab.helpText)
                    .tag(tab)
            }
        }
        .pickerStyle(.segmented)
        .controlSize(.large)
        .labelsHidden()
        .frame(minHeight: 32)
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .padding(.bottom, 6)
    }

    /// Photo identity and EXIF content. Only reached with an image open — the no-image case is
    /// handled one level up, before the tab switcher exists.
    private var infoContent: some View {
        InspectorScrollingContent {
            VStack(alignment: .leading, spacing: InspectorStyle.sectionSpacing) {
                InspectorPanelHeading(title: "Info")
                identitySection
                InfoGamutSection(viewModel: viewModel, isExpanded: $gamutExpanded)
                if let assetID = viewModel.maskingAssetID,
                   let source = viewModel.maskingSource {
                    InfoAnalysisSection(
                        viewModel: viewModel,
                        assetID: assetID,
                        source: source,
                        isExpanded: $analysisExpanded
                    )
                    .id(assetID)
                }
                editHistorySection
                metadataSection
            }
            .padding(InspectorStyle.contentInset)
        }
    }

    /// Do not persist this state: a newly opened photo must never trigger analysis unexpectedly.
    @State private var analysisExpanded = false
    @State private var gamutExpanded = false
    @State private var editHistoryExpanded = false
    @State private var snapshotName = ""
    @State private var expandedMetadataSections: Set<String> = ["Camera & Lens", "Exposure"]
    /// True while the sidebar toggle should stay pinned to the window's trailing edge.
    /// Closing keeps this set until the column animation finishes.
    @State private var sidebarAnchoredToTrailingEdge = false
    @State private var sidebarAnchorGeneration = 0

    /// The system inspector column animates a bit longer than the pane's own content.
    private static let sidebarAnchorReleaseDelay: Duration = .milliseconds(450)

    private func syncSidebarAnchor(presented: Bool) {
        sidebarAnchorGeneration += 1
        let generation = sidebarAnchorGeneration
        if presented || accessibilityReduceMotion {
            sidebarAnchoredToTrailingEdge = presented
            return
        }
        Task { @MainActor in
            try? await Task.sleep(for: Self.sidebarAnchorReleaseDelay)
            guard generation == sidebarAnchorGeneration else { return }
            sidebarAnchoredToTrailingEdge = false
        }
    }

    private var editHistorySection: some View {
        InspectorDisclosure("Edit History", isExpanded: $editHistoryExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Spacer()
                    Button { viewModel.refreshDurableEditHistory() } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.plain)
                    .help("Refresh edit history")
                }
                if let source = viewModel.virtualCopySourceDescription {
                    Label(source, systemImage: "square.on.square")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if viewModel.canCreateVirtualCopy {
                    Button {
                        viewModel.createVirtualCopy()
                    } label: {
                        Label(
                            viewModel.isCreatingVirtualCopy ? "Creating Virtual Copy…" : "Create Virtual Copy",
                            systemImage: "plus.square.on.square"
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(viewModel.isCreatingVirtualCopy)
                    .help("Create an independent library copy with its own edits and history. A virtual copy stores its own full copy of the original, so the original's size is added to the library for each copy.")
                }
                HStack(spacing: 6) {
                    TextField("Snapshot name", text: $snapshotName)
                        .textFieldStyle(.roundedBorder)
                    Button("Save") {
                        let name = snapshotName.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !name.isEmpty else { return }
                        viewModel.saveEditSnapshot(named: name)
                        snapshotName = ""
                    }
                    .disabled(snapshotName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if viewModel.durableEditHistory.isEmpty {
                    Text("No saved edits yet").font(.caption).foregroundStyle(.secondary)
                } else {
                    ForEach(viewModel.durableEditHistory.reversed(), id: \.revision) { entry in
                        let isCurrent = entry.revision == viewModel.durableCurrentEditRevision
                        Button {
                            viewModel.restoreEditRevision(entry.revision)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(entry.snapshotName ?? "Edit \(entry.revision)")
                                        .lineLimit(1)
                                    Text(entry.createdAt.formatted(date: .abbreviated, time: .shortened))
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if isCurrent {
                                    Text("Current")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.tint)
                                }
                            }
                            .contentShape(Rectangle())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .background(isCurrent ? KromoraTheme.primaryAccent.opacity(0.12) : .clear)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                        .help(isCurrent ? "Current edit history position" : "Navigate to this edit state")
                    }
                }
            }
            .padding(.top, 8)
        }
    }

    // MARK: - Histogram

    private var histogramSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                InspectorHeading(title: "Histogram", level: .section)
                    .lineLimit(1)
                    .fixedSize()
                Spacer(minLength: 4)
                if let histogram = viewModel.info.histogram {
                    clippingPercentage(
                        histogram.clippedHighlightsFraction, systemImage: "sun.max.fill", tint: .orange,
                        meaning: "of pixels clipped to pure white (highlight clipping)")
                    clippingPercentage(
                        histogram.clippedShadowsFraction, systemImage: "moon.fill", tint: .cyan,
                        meaning: "of pixels crushed to pure black (crushed shadows)")
                }
                // The percentages above matter more than this label, so it is what gives way when
                // the inspector is narrow.
                HistogramSourceBadge(viewModel: viewModel)
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)

            VStack(spacing: 0) {
                histogramPlot
                    .frame(height: 120)
                    .frame(maxWidth: .infinity)

                histogramModeSelector
            }
            // Keep the plot and its mode tabs on one edge-to-edge chart surface.
            .background(KromoraTheme.analysisBackground)
            .overlay(Rectangle().stroke(KromoraTheme.analysisBorder, lineWidth: 1))
        }
    }

    /// A compact percentage ("0.25%") that never wraps; a nonzero share below the displayed
    /// precision reads "<0.01%" rather than "0%". The meaning is in the tooltip and the
    /// accessibility label.
    private func clippingPercentage(
        _ fraction: Double, systemImage: String, tint: Color, meaning: String
    ) -> some View {
        let text = Self.clippingPercentText(fraction)
        let described = "\(text) \(meaning)"
        return Label(text, systemImage: systemImage)
            .lineLimit(1)
            .fixedSize()
            .layoutPriority(1)
            .foregroundStyle(fraction > 0 ? tint : .secondary)
            .help(described)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(described)
    }

    nonisolated static func clippingPercentText(_ fraction: Double) -> String {
        let clamped = min(1, max(0, fraction))
        if clamped > 0, clamped < 0.0001 { return "<0.01%" }
        return clamped.formatted(.percent.precision(.fractionLength(0...2)))
    }

    @ViewBuilder
    private var histogramPlot: some View {
        if let histogram = viewModel.info.histogram {
            // Curve modes morph through `HistogramChart.animatableData`; sample-based scopes have no
            // point correspondence between photos, so a new photo's samples crossfade in instead.
            ZStack {
                HistogramChart(data: histogram, channel: channel)
                    .id(channel.isSampleBased ? histogram.sampleIdentity : 0)
                    .transition(.opacity)
            }
            .animation(
                accessibilityReduceMotion ? nil : .easeInOut(duration: 0.45),
                value: histogram
            )
        } else if viewModel.info.isHistogramLoading {
            ProgressView().controlSize(.small)
        } else {
            Text(viewModel.info.histogramErrorMessage ?? "Histogram unavailable")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(12)
        }
    }

    private var histogramModeSelector: some View {
        HStack(spacing: 0) {
            ForEach(HistogramChart.Mode.allCases, id: \.self) { mode in
                let isSelected = channel == mode
                Button {
                    channel = mode
                } label: {
                    Text(mode.title)
                        .font(.system(.caption2, design: .monospaced))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .contentShape(Rectangle())
                        .background {
                            if isSelected {
                                KromoraTheme.primaryAccent.opacity(0.2)
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Histogram \(mode.accessibilityName)")
                .accessibilityValue(isSelected ? "Selected" : "Not selected")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .help("Show \(mode.accessibilityName) histogram")
                .overlay(alignment: .trailing) {
                    if mode != HistogramChart.Mode.allCases.last {
                        Rectangle()
                            .fill(KromoraTheme.analysisBorder)
                            .frame(width: 1)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Histogram mode")
        .overlay(alignment: .top) {
            Rectangle()
                .fill(KromoraTheme.analysisBorder)
                .frame(height: 1)
        }
    }

    @State private var channel: HistogramChart.Mode = .rgb

    // MARK: - Metadata

    private var identitySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Photo")
                .font(InspectorStyle.sectionTitle)
            metadataRow(ImageMetadata.Row(label: "Name", value: viewModel.currentPhotoName))
            metadataRow(ImageMetadata.Row(label: "File Type", value: viewModel.currentPhotoFileType))
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private var metadataSection: some View {
        let sections = viewModel.info.metadata.sections
        if sections.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("No metadata available for this image.")
                    .font(InspectorStyle.helperText)
                    .foregroundStyle(.secondary)
            }
        } else {
            VStack(alignment: .leading, spacing: InspectorStyle.sectionSpacing) {
                ForEach(sections) { section in
                    InspectorDisclosure(
                        section.title,
                        isExpanded: metadataExpansion(for: section.id)
                    ) {
                        VStack(alignment: .leading, spacing: 6) {
                            if section.title == "Location",
                               let coordinate = viewModel.info.metadata.gpsCoordinate {
                                InfoLocationCard(coordinate: coordinate)
                            } else {
                                ForEach(section.rows) { row in
                                    metadataRow(row)
                                }
                            }
                        }
                        .padding(.top, InspectorStyle.sectionContentInset)
                    }
                }
            }
        }
    }

    private func metadataRow(_ row: ImageMetadata.Row) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(row.label)
                .font(InspectorStyle.fieldLabel)
                .foregroundStyle(.secondary)
                .frame(width: 92, alignment: .leading)
            Text(row.value)
                .font(InspectorStyle.fieldValue)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func metadataExpansion(for sectionID: String) -> Binding<Bool> {
        Binding(
            get: { expandedMetadataSections.contains(sectionID) },
            set: { isExpanded in
                if isExpanded {
                    expandedMetadataSections.insert(sectionID)
                } else {
                    expandedMetadataSections.remove(sectionID)
                }
            }
        )
    }

    // MARK: - Empty state

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "info.circle")
                .font(.system(size: 28, weight: .thin))
                .foregroundStyle(.secondary.opacity(0.5))
            Text("Open an image to see its\nhistogram and EXIF data")
                .font(.caption)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}

// MARK: - Histogram chart

/// Canvas-drawn histogram. RGB mode overlays the three channels with additive
/// blending (overlaps brighten toward white, the classic look); single-channel
/// and luma modes draw one filled curve.
struct HistogramChart: View, @MainActor Animatable {
    enum Mode: Hashable, CaseIterable {
        case rgb, luma, red, green, blue, waveform, parade, vectorscope

        var title: String {
            switch self {
            case .rgb: "RGB"
            case .luma: "Luma"
            case .red: "R"
            case .green: "G"
            case .blue: "B"
            case .waveform: "W"
            case .parade: "P"
            case .vectorscope: "V"
            }
        }

        var isSampleBased: Bool {
            switch self {
            case .waveform, .parade, .vectorscope: true
            case .rgb, .luma, .red, .green, .blue: false
            }
        }

        var accessibilityName: String {
            switch self {
            case .rgb: "RGB"
            case .luma: "Luma"
            case .red: "Red"
            case .green: "Green"
            case .blue: "Blue"
            case .waveform: "Waveform"
            case .parade: "Parade"
            case .vectorscope: "Vectorscope"
            }
        }
    }

    let data: HistogramData
    let channel: Mode
    /// The in-flight interpolated bins. SwiftUI writes intermediate values through `animatableData`,
    /// and `body` plots this stored value directly so every animation frame draws what was set.
    private var plot: HistogramPlotValues

    init(data: HistogramData, channel: Mode) {
        self.data = data
        self.channel = channel
        plot = HistogramPlotValues(data: data)
    }

    var animatableData: HistogramPlotValues {
        get { plot }
        set { plot = newValue }
    }

    var body: some View {
        let values = plot
        Canvas { context, size in
            switch channel {
            case .rgb:
                fill(values.red, Color.red, in: context, size: size, blend: .plusLighter)
                fill(values.green, Color.green, in: context, size: size, blend: .plusLighter)
                fill(values.blue, Color.blue, in: context, size: size, blend: .plusLighter)
            case .luma:
                fill(values.luma, Color.white.opacity(0.85), in: context, size: size, blend: .normal)
            case .red:
                fill(values.red, Color.red, in: context, size: size, blend: .normal)
            case .green:
                fill(values.green, Color.green, in: context, size: size, blend: .normal)
            case .blue:
                fill(values.blue, Color.blue, in: context, size: size, blend: .normal)
            case .waveform:
                drawWaveform(in: context, size: size, channels: [.white])
            case .parade:
                for (index, color) in [Color.red, .green, .blue].enumerated() {
                    var pane = context
                    pane.translateBy(x: CGFloat(index) * size.width / 3, y: 0)
                    drawWaveform(in: pane, size: CGSize(width: size.width / 3, height: size.height),
                                 channels: [color], channelIndex: index)
                }
            case .vectorscope:
                drawVectorscope(in: context, size: size)
            }
        }
    }

    private func drawWaveform(in context: GraphicsContext, size: CGSize, channels: [Color], channelIndex: Int? = nil) {
        guard data.sampleWidth > 0, data.sampleHeight > 0,
              data.samples.count >= data.sampleWidth * data.sampleHeight * 3 else { return }
        var points = Path()
        for y in 0..<data.sampleHeight {
            for x in 0..<data.sampleWidth {
                let offset = (y * data.sampleWidth + x) * 3
                let red = Double(data.samples[offset])
                let green = Double(data.samples[offset + 1])
                let blue = Double(data.samples[offset + 2])
                let channelValue: Double
                if let channelIndex {
                    channelValue = channelIndex == 0 ? red : (channelIndex == 1 ? green : blue)
                } else {
                    channelValue = 0.2126 * red + 0.7152 * green + 0.0722 * blue
                }
                let level = min(max(channelValue, 0), 1)
                let px = CGFloat(x) / CGFloat(max(1, data.sampleWidth - 1)) * size.width
                let py = size.height * (1 - CGFloat(level))
                points.addEllipse(in: CGRect(x: px, y: py, width: 1.5, height: 1.5))
            }
        }
        context.fill(points, with: .color(channels[0].opacity(0.22)))
        if size.width > 30 {
            var grid = Path()
            for fraction in [0.25, 0.5, 0.75] {
                grid.move(to: CGPoint(x: 0, y: size.height * fraction))
                grid.addLine(to: CGPoint(x: size.width, y: size.height * fraction))
            }
            context.stroke(grid, with: .color(.white.opacity(0.12)), lineWidth: 0.5)
        }
    }

    private func drawVectorscope(in context: GraphicsContext, size: CGSize) {
        guard data.sampleWidth > 0, data.samples.count >= data.sampleWidth * data.sampleHeight * 3 else { return }
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let radius = min(size.width, size.height) * 0.45
        var grid = Path()
        grid.addEllipse(in: CGRect(x: center.x-radius, y: center.y-radius, width: radius*2, height: radius*2))
        grid.move(to: CGPoint(x: center.x-radius, y: center.y)); grid.addLine(to: CGPoint(x: center.x+radius, y: center.y))
        grid.move(to: CGPoint(x: center.x, y: center.y-radius)); grid.addLine(to: CGPoint(x: center.x, y: center.y+radius))
        context.stroke(grid, with: .color(.white.opacity(0.22)), lineWidth: 0.6)
        var points = Path()
        for offset in stride(from: 0, to: data.sampleWidth * data.sampleHeight * 3, by: 3) {
            let r = min(max(Double(data.samples[offset]), 0), 1)
            let g = min(max(Double(data.samples[offset+1]), 0), 1)
            let b = min(max(Double(data.samples[offset+2]), 0), 1)
            let u = (b - (0.299*r + 0.587*g + 0.114*b)) * 0.565
            let v = (r - (0.299*r + 0.587*g + 0.114*b)) * 0.713
            let p = CGPoint(x: center.x + CGFloat(u * 2) * radius, y: center.y - CGFloat(v * 2) * radius)
            points.addEllipse(in: CGRect(x: p.x, y: p.y, width: 2, height: 2))
        }
        context.fill(points, with: .color(.cyan.opacity(0.34)))
    }

    private func fill(
        _ norm: [CGFloat],
        _ color: Color,
        in context: GraphicsContext,
        size: CGSize,
        blend: GraphicsContext.BlendMode
    ) {
        guard norm.count > 1 else { return }
        let w = size.width
        let h = size.height
        let step = w / CGFloat(norm.count - 1)

        var path = Path()
        path.move(to: CGPoint(x: 0, y: h))
        for (i, v) in norm.enumerated() {
            let x = CGFloat(i) * step
            let y = h - v * h
            path.addLine(to: CGPoint(x: x, y: y))
        }
        path.addLine(to: CGPoint(x: w, y: h))
        path.closeSubpath()

        var ctx = context
        ctx.blendMode = blend
        ctx.fill(path, with: .color(color.opacity(channel == .rgb ? 0.75 : 0.9)))
    }
}

/// Four fixed-size normalized channels form the chart's animatable value. Keeping the vector in
/// normalized display space makes each transition independent of the source photo's pixel count.
struct HistogramPlotValues: VectorArithmetic {
    private static let binsPerChannel = 256
    private(set) var bins: [CGFloat]

    var red: [CGFloat] { Array(bins[0..<Self.binsPerChannel]) }
    var green: [CGFloat] { Array(bins[Self.binsPerChannel..<(2 * Self.binsPerChannel)]) }
    var blue: [CGFloat] { Array(bins[(2 * Self.binsPerChannel)..<(3 * Self.binsPerChannel)]) }
    var luma: [CGFloat] { Array(bins[(3 * Self.binsPerChannel)..<(4 * Self.binsPerChannel)]) }

    static var zero: HistogramPlotValues {
        HistogramPlotValues(bins: Array(repeating: 0, count: binsPerChannel * 4))
    }

    init(data: HistogramData) {
        bins = data.normalized(.red) + data.normalized(.green)
            + data.normalized(.blue) + data.normalized(.luma)
        guard bins.count == Self.binsPerChannel * 4 else {
            bins = Array(repeating: 0, count: Self.binsPerChannel * 4)
            return
        }
    }

    private init(bins: [CGFloat]) {
        self.bins = bins
    }

    static func + (lhs: HistogramPlotValues, rhs: HistogramPlotValues) -> HistogramPlotValues {
        HistogramPlotValues(bins: zip(lhs.bins, rhs.bins).map(+))
    }

    static func - (lhs: HistogramPlotValues, rhs: HistogramPlotValues) -> HistogramPlotValues {
        HistogramPlotValues(bins: zip(lhs.bins, rhs.bins).map(-))
    }

    mutating func scale(by rhs: Double) {
        bins = bins.map { $0 * CGFloat(rhs) }
    }

    var magnitudeSquared: Double {
        bins.reduce(0) { $0 + Double($1 * $1) }
    }
}

/// Owns the `document.crop` and `info.histogram` reads for the Info tab's analysis section, so the
/// inspector shell does not track `document` and a slider tick does not re-evaluate it.
private struct InfoAnalysisSection: View {
    let viewModel: AppViewModel
    let assetID: PhotoAssetID
    let source: ImageSource
    @Binding var isExpanded: Bool

    var body: some View {
        PhotoAnalysisInspectSection(
            coordinator: viewModel.photoAnalysisCoordinator,
            assetID: assetID,
            source: source,
            surface: viewModel.previewSurface,
            sourceSize: viewModel.sourceSize,
            crop: viewModel.document.crop,
            histogram: viewModel.info.histogram,
            isExpanded: $isExpanded,
            onUseEditingMask: { kind, result, pixels in
                viewModel.useInfoAnalysisMask(kind, demonstrated: result, pixels: pixels)
            }
        )
    }
}

/// Which rendering the histogram describes. Owns the `document` reads behind the label (Look and
/// visible-edit state) so the inspector shell stays out of `document`'s observation.
private struct HistogramSourceBadge: View {
    let viewModel: AppViewModel

    private var label: String {
        if viewModel.isShowingOriginal { return "Original" }
        if viewModel.selectedLook != nil { return "Graded" }
        return viewModel.isComparisonAvailable ? "Edited" : "Original"
    }

    var body: some View {
        Text(label)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.primary.opacity(0.08), in: Capsule())
    }
}

/// Compact map preview pinned at the photo's embedded GPS position, with selectable monospaced
/// latitude/longitude beneath. It never requests the user's location or reverse-geocodes; the
/// pin and values render even when map imagery cannot load.
struct InfoLocationCard: View {
    let coordinate: GPSCoordinate

    private var position: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: coordinate.latitude, longitude: coordinate.longitude)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Map(
                initialPosition: .region(
                    MKCoordinateRegion(
                        center: position,
                        latitudinalMeters: 2_000, longitudinalMeters: 2_000)),
                interactionModes: []
            ) {
                Marker("", coordinate: position)
            }
            .mapControlVisibility(.hidden)
            .id(coordinate)
            .frame(height: 120)
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .accessibilityLabel("Map of photo location")

            VStack(alignment: .leading, spacing: 2) {
                Text(coordinate.latitudeLabel)
                Text(coordinate.longitudeLabel)
            }
            .font(InspectorStyle.fieldValue.monospaced())
            .textSelection(.enabled)
        }
    }
}

// MARK: - Color gamut (KRMA-1132)

/// Owns the `info.histogram` read for the gamut disclosure. Collapsed by default; while collapsed it
/// does no work at all, and expanded it asks the engine for a bounded extended-linear Display P3
/// float sample of the presented frame, keyed on the histogram's sample identity so an unchanged
/// image never re-tallies.
private struct InfoGamutSection: View {
    let viewModel: AppViewModel
    @Binding var isExpanded: Bool
    @State private var tally: GamutTally?

    private struct TaskKey: Equatable {
        let expanded: Bool
        let sampleIdentity: Int?
    }

    var body: some View {
        let histogram = viewModel.info.histogram
        InspectorDisclosure("Color Gamut", isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 8) {
                if let tally {
                    GamutPlot(tally: tally)
                        .frame(height: 160)
                        .frame(maxWidth: .infinity)
                    Text(Self.summary(for: tally))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                } else {
                    Text(isExpanded && histogram != nil ? "Measuring…" : "Gamut unavailable")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .task(id: TaskKey(expanded: isExpanded, sampleIdentity: histogram?.sampleIdentity)) {
            guard isExpanded, histogram != nil else {
                if histogram == nil { tally = nil }
                return
            }
            let result = await viewModel.measureGamut()
            guard !Task.isCancelled else { return }
            tally = result
        }
    }

    static func summary(for tally: GamutTally) -> String {
        let srgb = tally.outsideSRGBFraction.formatted(.percent.precision(.fractionLength(0...1)))
        let base = "Edited image: \(srgb) of pixels outside sRGB."
        guard tally.measuresBeyondP3 else {
            return base + " Outside Display P3 is not measured; the preview sample is clamped to P3."
        }
        let p3 = tally.outsideP3Fraction.formatted(.percent.precision(.fractionLength(0...1)))
        return base + " \(p3) outside Display P3."
    }
}

/// u'v' density with the sRGB and Display P3 triangles over it. Draws at most
/// `GamutTally.gridSize`² cells, never pixels.
private struct GamutPlot: View {
    let tally: GamutTally

    var body: some View {
        Canvas { context, size in
            let n = GamutTally.gridSize
            let peak = Double(max(1, tally.densityPeak))
            let cellW = size.width / Double(n)
            let cellH = size.height / Double(n)
            for y in 0..<n {
                for x in 0..<n {
                    let count = tally.density[y * n + x]
                    guard count > 0 else { continue }
                    // Log scale: a few saturated pixels stay visible next to a neutral peak.
                    let level = log1p(Double(count)) / log1p(peak)
                    let rect = CGRect(x: Double(x) * cellW,
                                      y: size.height - Double(y + 1) * cellH,
                                      width: cellW + 0.5, height: cellH + 0.5)
                    context.fill(Path(rect), with: .color(.accentColor.opacity(0.15 + 0.85 * level)))
                }
            }
            func triangle(_ points: [CGPoint]) -> Path {
                var path = Path()
                for (i, p) in points.enumerated() {
                    let u = (p.x - GamutTally.uRange.lowerBound)
                        / (GamutTally.uRange.upperBound - GamutTally.uRange.lowerBound)
                    let v = (p.y - GamutTally.vRange.lowerBound)
                        / (GamutTally.vRange.upperBound - GamutTally.vRange.lowerBound)
                    let point = CGPoint(x: u * size.width, y: size.height - v * size.height)
                    if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
                }
                path.closeSubpath()
                return path
            }
            context.stroke(triangle(GamutTally.displayP3Primaries), with: .color(.primary.opacity(0.8)),
                           style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
            context.stroke(triangle(GamutTally.sRGBPrimaries), with: .color(.primary),
                           lineWidth: 1)
        }
        .aspectRatio(
            (GamutTally.uRange.upperBound - GamutTally.uRange.lowerBound)
                / (GamutTally.vRange.upperBound - GamutTally.vRange.lowerBound),
            contentMode: .fit
        )
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
        .accessibilityElement()
        .accessibilityLabel("Color gamut plot")
        .accessibilityValue(InfoGamutSection.summary(for: tally))
    }
}
#endif
