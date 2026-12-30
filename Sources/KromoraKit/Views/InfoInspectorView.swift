#if os(macOS)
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
                EditHistorySection(
                    viewModel: viewModel, isExpanded: $editHistoryExpanded,
                    snapshotName: $snapshotName, includesVirtualCopies: true)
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

    // MARK: - Histogram

    private var histogramSection: some View {
        HistogramPanel(
            style: .inspector,
            data: viewModel.info.histogram,
            isLoading: viewModel.info.isHistogramLoading,
            errorMessage: viewModel.info.histogramErrorMessage ?? "Histogram unavailable",
            modes: HistogramChart.Mode.allCases,
            selection: $channel,
            height: 120,
            showsClipping: true,
            accessory: { HistogramSourceBadge(viewModel: viewModel) })
    }

    @State private var channel: HistogramChart.Mode = .rgb

    // MARK: - Metadata

    private var identitySection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Photo")
                .font(InspectorStyle.sectionTitle)
            ForEach(
                ImageMetadata.identityRows(
                    name: viewModel.currentPhotoName, fileType: viewModel.currentPhotoFileType)
            ) { PhotoMetadataRow(row: $0, layout: .columns) }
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
                        PhotoMetadataSectionRows(
                            section: section,
                            coordinate: viewModel.info.metadata.gpsCoordinate,
                            layout: .columns)
                        .padding(.top, InspectorStyle.sectionContentInset)
                    }
                }
            }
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
