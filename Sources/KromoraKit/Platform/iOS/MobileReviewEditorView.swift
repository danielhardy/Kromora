#if os(iOS)
    import SwiftUI
    import UIKit

    enum MobileStage: Equatable {
        case library
        case review
        case edit
    }

    /// The tools along the bottom of the editor. Crop is a workspace over the current tool, so it is
    /// never the selected one.
    private enum MobileEditTool: String, CaseIterable, Identifiable {
        case light = "Light"
        case color = "Color"
        case effects = "Effects"
        case looks = "Looks"
        case masks = "Masks"
        case crop = "Crop"
        case retouch = "Retouch"

        var id: Self { self }

        var symbol: String {
            switch self {
            case .light: "sun.max"
            case .color: "drop"
            case .effects: "sparkle"
            case .looks: "camera.filters"
            case .masks: "square.circle"
            case .crop: "crop"
            case .retouch: "eraser"
            }
        }
    }

    /// Review and Edit share the one active document and preview owned by AppViewModel. The stage only
    /// changes navigation chrome; it never creates a second session or edit model.
    @MainActor
    struct MobileReviewEditorView: View {
        let viewModel: AppViewModel
        @Binding var stage: MobileStage
        let toggleSidebar: () -> Void
        let onBack: () -> Void
        @State private var curveState = ToneCurvePanelState()
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.displayScale) private var displayScale
        @Environment(\.scenePhase) private var scenePhase
        @Environment(\.horizontalSizeClass) private var horizontalSizeClass
        @State private var arbiter = CanvasTouchArbiter()
        @State private var isCanvasInteracting = false
        @State private var viewportSize = CGSize.zero
        @State private var isInfoPresented = false
        @State private var tool: MobileEditTool = .light
        /// The open mask, its selected part and its sheet, which rotation and resizing keep.
        @State private var maskState = MaskEditorState()
        @State private var selectedAdjustments: [MobileEditTool: String] = [:]
        @State private var colorState = ColorToolState()
        @State private var retouchState = RetouchPanelState()
        /// The tool whose full panel is open in a sheet.
        @State private var detailTool: MobileEditTool?
        /// The bottom tools, which grow with the text in them.
        @ScaledMetric(relativeTo: .caption) private var toolRowHeight: CGFloat = 60
        @State private var exportPresentation: ExportPresentation?
        @State private var comparison = ReviewComparison()
        @GestureState private var isPinchActive = false
        @GestureState private var isDragActive = false

        /// Room for the corner handles. The photo and the crop overlay take the same inset, which
        /// keeps the frame registered with the pixels it crops.
        private static let cropHandleMargin: CGFloat = 12

        private var canvasState: CanvasInteractionState { viewModel.canvasState }
        private var maskingState: MaskInteractionState { viewModel.maskInteractionState }
        private var imageExtent: CGRect {
            viewModel.previewSurface.presentationImageExtent ?? .zero
        }
        private var isPreviewLoading: Bool {
            viewModel.isLoading || viewModel.previewState == .loading
        }
        private var showsCanvas: Bool {
            viewModel.previewSurface.showsCanvas(isLoading: isPreviewLoading)
        }
        private var photoName: String {
            viewModel.collection.selectedItem?.displayName ?? "Photo"
        }
        private var showsOriginal: Bool { comparison.showsOriginal(in: viewModel) }
        private func paneLayout(_ size: CGSize) -> ReviewPaneLayout {
            let minimumWidth = ReviewPaneLayout.minimumSideBySideWidth(
                isRegularSizeClass: horizontalSizeClass == .regular)
            // Crop, mask and retouch overlays work on one photo, so those tools show one.
            let editsOnCanvas = canvasState.isCropToolActive
                || (stage == .edit && (tool == .masks || tool == .retouch))
            return ReviewPaneLayout(
                canvasSize: size,
                isSplit: viewModel.isSideBySideVisible && !editsOnCanvas
                    && size.width >= minimumWidth)
        }
        private var canvasAccessibilityValue: String {
            if !showsCanvas {
                return "\(photoName), \(isPreviewLoading ? "Loading" : "Unavailable")"
            }
            // The canvas is one accessibility element, so it names the presented frames itself.
            let frames =
                paneLayout(viewportSize).isSplit
                ? "Original and Edited side by side" : showsOriginal ? "Original" : "Edited"
            let zoom = canvasState.navigation.zoomAccessibilityValue
            #if DEBUG
                if MobileUITestLaunch.current != nil, let assetID = viewModel.activeAssetID {
                    let maskStrokeCount = viewModel.document.localAdjustments
                        .flatMap(\.components)
                        .reduce(0) { count, component in
                            guard case .brush(let definition) = component.source else {
                                return count
                            }
                            return count + definition.strokes.count
                        }
                    // Ahead of the zoom, which stays last as it is for VoiceOver. `revision`
                    // counts this process's edits; `saved edit` is the package's current
                    // revision, which survives a relaunch.
                    return [
                        photoName,
                        frames,
                        "asset \(assetID)",
                        "revision \(viewModel.editedThumbnailDocumentRevision(for: assetID))",
                        "mask strokes \(maskStrokeCount)",
                        "exposure \(viewModel.document.light.exposure)",
                        "saved edit \(viewModel.durableCurrentEditRevision)",
                        zoom,
                    ].joined(separator: ", ")
                }
            #endif
            return "\(photoName), \(frames), \(zoom)"
        }

        var body: some View {
            GeometryReader { geometry in
                let layout = EditorWindowLayout(size: geometry.size)
                // Where the window has a column for it, information takes that instead of a sheet.
                let docksInformation = stage == .edit
                    ? layout.arrangement != .stacked : layout.arrangement == .sideBySide
                let histogramDemand = HistogramDemand(
                    showsEditor: stage == .edit,
                    showsInformation: isInfoPresented || (stage == .review && docksInformation),
                    isInBackground: scenePhase == .background)
                Group {
                    if stage == .edit {
                        editor(size: geometry.size, layout: layout)
                    } else {
                        reviewWorkspace(layout)
                    }
                }
                .onChange(of: histogramDemand.isVisible, initial: true) { _, isVisible in
                    viewModel.inspectorState.isHistogramVisible = isVisible
                }
                .background(KromoraTheme.canvasBackground)
                .sheet(
                    isPresented: Binding(
                        // The Look browser is itself a sheet, and presents this from there.
                        get: { viewModel.lookSave.isSheetPresented && detailTool != .looks },
                        set: { if !$0 && detailTool != .looks { viewModel.dismissSaveLook() } }
                    )
                ) {
                    lookSaveSheet
                }
                .modifier(SelectiveCopySheetModifier(viewModel: viewModel))
                .modifier(MobileMaskSheet(
                    viewModel: viewModel, state: maskState,
                    isShown: stage == .edit && tool == .masks
                        && layout.arrangement == .stacked && !canvasState.isCropToolActive))
                .onChange(of: viewModel.document.localAdjustments.flatMap(\.components).map(\.id)) {
                    maskState.adoptNewParts(in: viewModel)
                }
                // Rotating into a docked layout dismisses the sheet without closing information.
                .sheet(
                    isPresented: Binding(
                        get: { isInfoPresented && !docksInformation },
                        set: { if !$0 && !docksInformation { isInfoPresented = false } }
                    )
                ) {
                    photoInformation(onClose: { isInfoPresented = false })
                        .presentationDetents([.medium, .large])
                }
                // The item form hands the captured request to the sheet itself. A separate optional
                // that only the content closure reads presents blank the first time.
                .sheet(item: $exportPresentation) { presentation in
                    let request = presentation.request
                    MobileSingleExportSheet(
                        request: request,
                        initialFormat: viewModel.export.lastUsedFormat,
                        initialQuality: viewModel.export.lastUsedQuality,
                        initialFilenamePolicy: viewModel.export.lastUsedFilenamePolicy,
                        prepare: { options, fileName in
                            await viewModel.exportWorkflow.stageSingleExport(
                                request: request, options: options, fileName: fileName
                            )
                        },
                        cancelStagedExport: {
                            viewModel.exportWorkflow.discardStagedSingleExport()
                        },
                        deliverToPhotos: { staged in
                            try await viewModel.exportWorkflow
                                .deliverStagedSingleExportToPhotos(staged)
                        },
                        finishDelivery: { staged, completed, error in
                            viewModel.exportWorkflow.finishStagedSingleExport(
                                staged, completed: completed, error: error
                            )
                        }
                    )
                    .presentationDetents([.medium, .large])
                }
                .sheet(item: $detailTool) { item in
                    detailSheet(item)
                }
                .onChange(of: stage) {
                    // The editor always opens on Light.
                    isInfoPresented = false
                    tool = .light
                    curveState.tab = .basic
                    colorState.tab = .basic
                    retouchState.isNudging = false
                    detailTool = nil
                    comparison.dismiss(in: viewModel)
                    viewModel.cancelWhiteBalanceSampling()
                    updateMaskingWorkspace()
                    updateRetouchArming()
                }
                .onChange(of: tool) {
                    viewModel.cancelWhiteBalanceSampling()
                    updateMaskingWorkspace()
                    updateRetouchArming()
                }
                // Crop disarms the brush, and Retouch takes it up again afterwards.
                .onChange(of: canvasState.isCropToolActive) { updateRetouchArming() }
                .onChange(of: colorState.tab) { viewModel.cancelWhiteBalanceSampling() }
                // Sampling needs the photo, which the sheet covers.
                .onChange(of: viewModel.whiteBalance.isSampling) { _, isSampling in
                    if isSampling { detailTool = nil }
                }
                .onChange(of: viewModel.activeAssetID) { _, _ in
                    maskState.photoChanged(in: viewModel)
                    detailTool = nil
                    curveState.pointIndex = nil
                    retouchState.isNudging = false
                    viewModel.retouchWorkflow.cancelGesture()
                    viewModel.cancelMaskGesture()
                    updateMaskingWorkspace()
                }
                .onChange(of: viewModel.isLoading) { wasLoading, isLoading in
                    if wasLoading, !isLoading { updateMaskingWorkspace() }
                }
                .onAppear {
                    maskState.photoChanged(in: viewModel)
                    updateMaskingWorkspace()
                    updateRetouchArming()
                }
                .onDisappear {
                    viewModel.retouchWorkflow.setArmed(false)
                    viewModel.closeMaskingWorkspace()
                    comparison.dismiss(in: viewModel)
                    viewModel.cancelWhiteBalanceSampling()
                    viewModel.inspectorState.isHistogramVisible = false
                }
            }
            // The keyboard must not change the window arrangement while a value field is active:
            // replacing the controls would discard the field and its uncommitted entry.
            .ignoresSafeArea(.keyboard)
        }

        private var lookSaveSheet: some View {
            // Full height: a medium detent truncates the omitted-edits warning.
            LookSaveSheet(coordinator: viewModel.lookSave)
                .presentationDetents([.large])
        }

        private func reviewWorkspace(_ workspace: EditorWindowLayout) -> some View {
            let roomy = workspace.arrangement == .sideBySide
            return HStack(spacing: 0) {
                VStack(spacing: 0) {
                    canvas.frame(maxWidth: .infinity, maxHeight: .infinity)
                    if roomy { filmstrip }
                }
                if roomy {
                    photoInformation(onClose: nil)
                        .frame(width: 300)
                        .frame(maxHeight: .infinity)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if !roomy {
                    Button("Photo information", systemImage: "info.circle") {
                        isInfoPresented = true
                    }
                    .buttonStyle(.borderedProminent)
                    .padding(12)
                }
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: onBack) {
                        Label("Library", systemImage: "chevron.backward")
                    }
                    .accessibilityHint("Returns to the Library with your selection preserved")
                }
                if horizontalSizeClass == .regular {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Toggle Library Sidebar", systemImage: "sidebar.left", action: toggleSidebar)
                            .accessibilityIdentifier("mobile-toggle-sidebar")
                    }
                }
                ToolbarItem(placement: .principal) {
                    Text("Review").font(.headline)
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button("Previous Photo", systemImage: "chevron.left") {
                        moveSelection(by: -1)
                    }
                    .disabled(!viewModel.collection.hasPreviousSelection)
                    Button("Next Photo", systemImage: "chevron.right") {
                        moveSelection(by: 1)
                    }
                    .disabled(!viewModel.collection.hasNextSelection)
                    Button {
                        comparison.toggle(in: viewModel)
                    } label: {
                        Label(
                            showsOriginal ? "Show Edited" : "Show Original",
                            systemImage: "circle.lefthalf.filled"
                        )
                    }
                    .accessibilityIdentifier("mobile-review-before-after")
                    .accessibilityHint("Shows the original photo without changing edits")
                    Button {
                        comparison.toggleSideBySide(in: viewModel)
                    } label: {
                        Label("Side by Side", systemImage: "rectangle.split.2x1")
                    }
                    .disabled(viewportSize.width < ReviewPaneLayout.minimumSideBySideWidth(isRegularSizeClass: horizontalSizeClass == .regular))
                    .accessibilityIdentifier("mobile-review-side-by-side")
                    Button("Edit Photo", systemImage: "slider.horizontal.3") {
                        stage = .edit
                    }
                }
            }
        }

        // MARK: - Stacked editor

        /// The photo takes what the fixed rows leave, so it holds still as the tools change.
        private func editor(size: CGSize, layout: EditorWindowLayout) -> some View {
            let side = layout.arrangement != .stacked
            let wide = layout.arrangement == .sideBySide
            let cropping = canvasState.isCropToolActive
            // One height for every tool, so the photo holds still as they change. The mixer's
            // swatches and the grading wheels are the exception, and take more where it is short.
            let needed: CGFloat =
                switch (tool, colorState.tab) {
                case (.color, .mixer): 296
                case (.color, .grading): 352
                // The mask and part rows sit over the same dial as the other tools.
                case (.masks, _): 340
                // The tool row sits over the same dial as the other tools.
                case (.retouch, _): 208
                default: 0
                }
            let controlsHeight = max(
                140,
                min(
                    max(layout.stackedControlsHeightLimit, needed),
                    size.height - toolRowHeight - 144))
            return HStack(spacing: 0) {
                VStack(spacing: 0) {
                    if !cropping {
                        editorHeader(showsHistogram: !wide)
                    } else if !side {
                        CropActionBar(viewModel: viewModel)
                    }
                    canvas.frame(maxWidth: .infinity, maxHeight: .infinity)
                        // Above the canvas and its gestures, so painting never moves the photo.
                        .overlay { retouchLayer }
                        .overlay(alignment: .bottom) {
                            if !wide && showsRetouch {
                                retouchSelection.padding(8)
                            }
                        }
                        // Outside the canvas and its gestures, so curve touches never pan or zoom.
                        .overlay(alignment: .bottom) {
                            if !side && showsCurveOverlay {
                                ToneCurveGraph(
                                    viewModel: viewModel, state: curveState, drawsScrim: true)
                                    .frame(maxHeight: 250)
                            }
                        }
                        .overlay(alignment: .bottomTrailing) {
                            if !side && !cropping && tool == .masks
                                && !viewModel.visibleMaskLayers.isEmpty {
                                MaskOverlayToggle(viewModel: viewModel, showsTitle: true)
                                    .padding(8)
                            }
                        }
                    if wide && !cropping {
                        filmstrip
                    }
                    if !side {
                        editorControls(height: controlsHeight + (cropping ? toolRowHeight : 0))
                            .frame(maxWidth: 700)
                            .frame(maxWidth: .infinity)
                        if !cropping { editorToolRow }
                    }
                }
                if side {
                    VStack(spacing: 0) {
                        if cropping {
                            CropActionBar(viewModel: viewModel)
                            ScrollView {
                                CropControls(viewModel: viewModel, wraps: true)
                                    .padding(.horizontal, 12)
                            }
                            .scrollBounceBehavior(.basedOnSize)
                            .accessibilityIdentifier("mobile-crop-workspace")
                        } else if isInfoPresented {
                            photoInformation(onClose: { isInfoPresented = false })
                        } else if wide {
                            sidePanel
                        } else {
                            editorControls(height: max(140, size.height), alignment: .top)
                        }
                    }
                    .frame(width: wide ? 300 : min(300, size.width * 0.36))
                    if !cropping { editorToolColumn(width: wide ? 72 : 68) }
                }
            }
            .toolbar(.hidden, for: .navigationBar)
        }

        private func photoInformation(onClose: (() -> Void)?) -> some View {
            PhotoInfoView(viewModel: viewModel, histogramHeight: 118, onClose: onClose)
        }

        private var sidePanel: some View {
            EditorSidePanel(histogram: viewModel.info.histogram,
                            isHistogramLoading: viewModel.info.isHistogramLoading,
                            showInformation: { isInfoPresented = true }) {
                    if tool == .light && curveState.tab == .curve {
                        lightTabs(showsVisibility: false)
                        panelCurve
                    } else if tool == .color && colorState.tab != .basic {
                        colorTabs
                        EditorAutoStatus(viewModel: viewModel, showsCancel: true)
                        if colorState.tab == .mixer {
                            ColorMixerEditor(viewModel: viewModel, state: colorState, wraps: true)
                            ColorMixerHint()
                        } else {
                            ColorGradingEditor(
                                viewModel: viewModel, state: colorState, wheelDiameter: 84,
                                isNarrow: true)
                        }
                    } else if tool == .light || tool == .color || tool == .effects {
                        if tool == .light { lightTabs(showsVisibility: false) }
                        if tool == .color { colorTabs }
                        EditorAdjustmentPanel(
                            viewModel: viewModel,
                            group: tool == .light ? .light : tool == .color ? .color : .effects,
                            selection: Binding(
                                get: { selectedAdjustments[tool] ?? "" },
                                set: { selectedAdjustments[tool] = $0 }),
                            showDetails: { detailTool = tool }
                        ) {
                            if viewModel.whiteBalance.isSampling {
                                WhiteBalanceSampleBar(viewModel: viewModel)
                            }
                        }
                    } else if tool == .looks {
                        EditorAutoStatus(viewModel: viewModel, showsCancel: true)
                        LookEditorControls(
                            viewModel: viewModel, layout: .grid(columns: 3),
                            showMore: { detailTool = .looks })
                    } else if tool == .masks {
                        EditorAutoStatus(viewModel: viewModel, showsCancel: true)
                        MaskEditorControls(
                            viewModel: viewModel, state: maskState, layout: .panel,
                            offersPencilOnly: true)
                            .id(viewModel.activeAssetID)
                    } else if tool == .retouch {
                        EditorAutoStatus(viewModel: viewModel, showsCancel: true)
                        RetouchControls(
                            viewModel: viewModel, state: retouchState, layout: .list,
                            offersPencilOnly: true)
                            .id(viewModel.activeAssetID)
                    }
            }
        }

        private var filmstrip: some View {
            FilmstripView(
                collection: viewModel.collection, settings: viewModel.settings,
                viewModel: viewModel,
                onSelect: { index, modifiers in
                    viewModel.selectCollectionImage(at: index, modifiers: modifiers)
                }, thumbnailSize: 64, centersShortContent: true
            )
            .frame(height: 96)
        }

        private func editorToolColumn(width: CGFloat) -> some View {
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(MobileEditTool.allCases) { item in
                        Button {
                            isInfoPresented = false
                            if item == .crop {
                                viewModel.cancelWhiteBalanceSampling()
                                viewModel.beginCrop()
                            } else { tool = item }
                        } label: {
                            VStack(spacing: 4) {
                                Image(systemName: item.symbol).font(.system(size: 18))
                                Text(item.rawValue).font(.caption)
                            }
                            .foregroundStyle(tool == item ? KromoraTheme.primaryAccent : .secondary)
                            .frame(width: width).frame(minHeight: 52)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(item.rawValue)
                        .accessibilityAddTraits(tool == item ? .isSelected : [])
                        .accessibilityIdentifier("mobile-tool-\(item.rawValue.lowercased())")
                    }
                }
            }.frame(width: width)
        }

        private func editorHeader(showsHistogram: Bool) -> some View {
            HStack(spacing: 4) {
                headerButton("Library", systemImage: "chevron.backward", action: onBack)
                    .accessibilityHint("Returns to the Library with your selection preserved")
                if horizontalSizeClass == .regular {
                    headerButton("Toggle Library Sidebar", systemImage: "sidebar.left", action: toggleSidebar)
                        .accessibilityIdentifier("mobile-toggle-sidebar")
                }
                headerButton("Undo", systemImage: "arrow.uturn.backward") { viewModel.undo() }
                    .disabled(!viewModel.canUndo)
                    .accessibilityIdentifier("mobile-edit-undo")
                headerButton("Redo", systemImage: "arrow.uturn.forward") { viewModel.redo() }
                    .disabled(!viewModel.canRedo)
                    .accessibilityIdentifier("mobile-edit-redo")
                Spacer(minLength: 0)
                if showsHistogram {
                    EditorHistogram(histogram: viewModel.info.histogram,
                                    isLoading: viewModel.info.isHistogramLoading,
                                    height: 34,
                                    showInformation: { isInfoPresented = true })
                        .frame(width: 128)
                }
                Spacer(minLength: 0)
                compareButton
                    .contextMenu {
                        if !showsHistogram {
                            Button("Side by Side", systemImage: "rectangle.split.2x1") {
                                comparison.toggleSideBySide(in: viewModel)
                            }
                        }
                    }
                shareMenu
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 8)
        }

        private func headerButton(
            _ title: String, systemImage: String, action: @escaping () -> Void
        ) -> some View {
            Button(action: action) {
                Label(title, systemImage: systemImage)
                    .labelStyle(.iconOnly)
                    .font(.system(size: 19))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
        }

        /// Shows the original only while held. VoiceOver cannot hold, so activating it toggles.
        private var compareButton: some View {
            Button {
            } label: {
                Image(systemName: "circle.lefthalf.filled")
                    .font(.system(size: 19))
                    .foregroundStyle(showsOriginal ? KromoraTheme.primaryAccent : .primary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(
                HoldButtonStyle { isHeld in
                    if isHeld != showsOriginal { comparison.toggle(in: viewModel) }
                }
            )
            .accessibilityLabel(showsOriginal ? "Show Edited" : "Compare with Original")
            .accessibilityHint("Hold to see the original photo without changing edits")
            .accessibilityAction { comparison.toggle(in: viewModel) }
            .accessibilityIdentifier("mobile-editor-compare")
        }

        private var shareMenu: some View {
            Menu {
                Button("Export Photo", systemImage: "square.and.arrow.up") {
                    // Capture before the sheet suspends this view. Later selection, edits or Looks
                    // cannot alter the admitted render.
                    exportPresentation = viewModel.exportSingleRequest.map(ExportPresentation.init)
                }
                .disabled(viewModel.exportSingleRequest == nil || viewModel.isExporting)
                .accessibilityIdentifier("mobile-single-image-export")
                Divider()
                Button("Copy All Edits", systemImage: "doc.on.doc") { viewModel.copyAllEdits() }
                Button("Copy Selected Edits…", systemImage: "slider.horizontal.3") {
                    viewModel.presentSelectiveCopyDialog()
                }
                Button("Paste Edits", systemImage: "doc.on.clipboard") { viewModel.pasteEdits() }
                    .disabled(!viewModel.canPasteEdits)
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 19))
                    .foregroundStyle(KromoraTheme.primaryAccent)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Share")
            .accessibilityIdentifier("mobile-editor-share")
        }

        /// Everything between the photo and the tools. Its height is fixed, and what arrives while
        /// editing (sampling, Auto messages) shares it rather than pushing the photo.
        @ViewBuilder
        private func editorControls(height: CGFloat, alignment: Alignment = .bottom) -> some View {
            Group {
                if canvasState.isCropToolActive {
                    // The side column holds its own crop controls, under the action bar.
                    ScrollView {
                        CropControls(viewModel: viewModel)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .accessibilityIdentifier("mobile-crop-workspace")
                } else {
                    switch tool {
                    case .light:
                        // A stacked window draws the curve over the photo; a side column holds it.
                        let isSide = alignment == .top
                        VStack(spacing: 0) {
                            lightTabs(showsVisibility: !isSide)
                            ScrollView {
                                Group {
                                    if curveState.tab == .basic {
                                        dialControls
                                    } else if isSide {
                                        panelCurve
                                    } else {
                                        VStack(spacing: 4) {
                                            EditorAutoStatus(viewModel: viewModel, showsCancel: true)
                                            ToneCurveControls(viewModel: viewModel, state: curveState)
                                        }
                                    }
                                }
                                .frame(minHeight: max(0, height - 48), alignment: alignment)
                            }
                            .scrollBounceBehavior(.basedOnSize)
                        }
                    case .color:
                        let isSide = alignment == .top
                        VStack(spacing: 0) {
                            if colorState.tab == .mixer && !isSide { ColorMixerHint() }
                            colorTabs
                            ScrollView {
                                colorControls(isSide: isSide)
                                    .frame(
                                        minHeight: max(
                                            0,
                                            height - (colorState.tab == .mixer && !isSide ? 66 : 48)),
                                        alignment: alignment)
                            }
                            .scrollBounceBehavior(.basedOnSize)
                        }
                    case .effects:
                        // Scrolls only where a short window cannot hold the dial and its messages.
                        ScrollView {
                            dialControls
                                .frame(minHeight: height, alignment: alignment)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                    case .looks:
                        // Scrolls only where a short window cannot hold the dial and the strip.
                        ScrollView {
                            VStack(spacing: 4) {
                                EditorAutoStatus(viewModel: viewModel, showsCancel: true)
                                LookEditorControls(
                                    viewModel: viewModel, showMore: { detailTool = .looks })
                                    .id(viewModel.activeAssetID)
                            }
                            .frame(minHeight: height, alignment: alignment)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                    case .masks:
                        VStack(spacing: 4) {
                            EditorAutoStatus(viewModel: viewModel, showsCancel: true)
                            MaskEditorControls(
                                viewModel: viewModel, state: maskState,
                                layout: alignment == .top ? .column : .stacked,
                                offersPencilOnly: true)
                                .id(viewModel.activeAssetID)
                        }
                    case .retouch:
                        // Scrolls only where a short window cannot hold the dial and its row.
                        ScrollView {
                            VStack(spacing: 4) {
                                EditorAutoStatus(viewModel: viewModel, showsCancel: true)
                                RetouchControls(
                                    viewModel: viewModel, state: retouchState,
                                    offersPencilOnly: true)
                                    .id(viewModel.activeAssetID)
                            }
                            .frame(minHeight: height, alignment: alignment)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                    case .crop:
                        EmptyView()
                    }
                }
            }
            .frame(height: height)
            .clipped()
        }

        private var dialControls: some View {
            VStack(spacing: 4) {
                // Sampling adds its bar above the dial, so the values stay readable while choosing.
                if viewModel.whiteBalance.isSampling {
                    Text("Touch a neutral area, then select Done to apply")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    WhiteBalanceSampleBar(viewModel: viewModel)
                } else {
                    EditorAutoStatus(viewModel: viewModel)
                }
                EditorAdjustmentControls(
                    controls: adjustments,
                    selection: Binding(
                        get: { selectedAdjustments[tool] ?? "" },
                        set: { selectedAdjustments[tool] = $0 })
                ) {
                    if tool == .light { EditorAutoAction(viewModel: viewModel) }
                    if tool == .color { EditorWhiteBalanceActions(viewModel: viewModel) }
                } trailing: {
                    if tool == .light {
                        EditorResetLightAction(viewModel: viewModel)
                    } else if tool == .color {
                        EditorResetColorAction(viewModel: viewModel)
                    } else {
                        Button {
                            detailTool = tool
                        } label: {
                            EditorItemChip(title: "More", systemImage: "ellipsis")
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("editor-more-\(tool.rawValue.lowercased())")
                    }
                }
                // Another tool starts its row from the beginning.
                .id(tool)
            }
        }

        private var showsCurveOverlay: Bool {
            tool == .light && curveState.tab == .curve && curveState.isCurveVisible
                && !canvasState.isCropToolActive
        }

        private var colorTabs: some View {
            EditorSubtabRow(selection: Bindable(colorState).tab) {
                ColorToolResetAction(viewModel: viewModel, tab: colorState.tab)
            }
        }

        @ViewBuilder
        private func colorControls(isSide: Bool) -> some View {
            switch colorState.tab {
            case .basic:
                dialControls
            case .mixer:
                VStack(spacing: 4) {
                    EditorAutoStatus(viewModel: viewModel, showsCancel: true)
                    ColorMixerEditor(viewModel: viewModel, state: colorState, wraps: isSide)
                    if isSide { ColorMixerHint() }
                }
            case .grading:
                VStack(spacing: 4) {
                    EditorAutoStatus(viewModel: viewModel, showsCancel: true)
                    ColorGradingEditor(
                        viewModel: viewModel, state: colorState,
                        wheelDiameter: isSide ? 84 : 108, isNarrow: isSide)
                }
            }
        }

        private func lightTabs(showsVisibility: Bool) -> some View {
            EditorSubtabRow(selection: Bindable(curveState).tab) {
                if curveState.tab == .curve {
                    ToneCurveTabActions(
                        viewModel: viewModel, state: curveState, showsVisibility: showsVisibility)
                }
            }
        }

        /// The curve in a side column, above its controls.
        private var panelCurve: some View {
            VStack(spacing: 4) {
                EditorAutoStatus(viewModel: viewModel, showsCancel: true)
                ToneCurveGraph(viewModel: viewModel, state: curveState)
                    .frame(height: 220)
                ToneCurveControls(viewModel: viewModel, state: curveState, wraps: true)
            }
        }

        private var adjustments: [AdjustmentValue] {
            switch tool {
            case .light: AdjustmentValue.lightControls(in: viewModel)
            case .color: AdjustmentValue.colorControls(in: viewModel)
            case .effects: AdjustmentValue.effectsControls(in: viewModel)
            case .looks, .masks, .crop, .retouch: []
            }
        }

        /// What the dial does not cover: the Effects detail rows and the Look browser.
        private func detailSheet(_ item: MobileEditTool) -> some View {
            NavigationStack {
                Group {
                    if item == .looks {
                        LookInspectorView(viewModel: viewModel)
                            .sheet(
                                isPresented: Binding(
                                    get: { viewModel.lookSave.isSheetPresented },
                                    set: { if !$0 { viewModel.dismissSaveLook() } })
                            ) {
                                lookSaveSheet
                            }
                    } else {
                        EffectsInspectorView(viewModel: viewModel)
                    }
                }
                .id(viewModel.activeAssetID)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    // At full height the sheet covers the editor's own Undo and Redo.
                    ToolbarItemGroup(placement: .topBarLeading) {
                        Button("Undo", systemImage: "arrow.uturn.backward") { viewModel.undo() }
                            .disabled(!viewModel.canUndo)
                            .accessibilityIdentifier("mobile-detail-undo")
                        Button("Redo", systemImage: "arrow.uturn.forward") { viewModel.redo() }
                            .disabled(!viewModel.canRedo)
                            .accessibilityIdentifier("mobile-detail-redo")
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { detailTool = nil }
                    }
                }
            }
            .presentationDetents([.medium, .large])
            // Half height keeps the photo in view, and scrolling stays in the panel.
            .presentationBackgroundInteraction(.enabled(upThrough: .medium))
            .presentationContentInteraction(.scrolls)
            .presentationDragIndicator(.visible)
        }

        private var editorToolRow: some View {
            ScrollView(.horizontal) {
                HStack(spacing: 2) {
                    ForEach(MobileEditTool.allCases) { item in
                        Button {
                            isInfoPresented = false
                            if item == .crop {
                                viewModel.cancelWhiteBalanceSampling()
                                viewModel.beginCrop()
                            } else {
                                tool = item
                            }
                        } label: {
                            VStack(spacing: 4) {
                                Image(systemName: item.symbol)
                                    .font(.system(size: 18))
                                    .frame(height: 22)
                                Text(item.rawValue)
                                    .font(.caption.weight(tool == item ? .semibold : .regular))
                                    .lineLimit(1)
                                    .fixedSize()
                            }
                            .foregroundStyle(tool == item ? KromoraTheme.primaryAccent : .secondary)
                            .frame(minWidth: 60, minHeight: 52)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(item.rawValue)
                        .accessibilityAddTraits(tool == item ? .isSelected : [])
                        .accessibilityIdentifier("mobile-tool-\(item.rawValue.lowercased())")
                    }
                }
                .padding(.horizontal, 4)
            }
            .scrollIndicators(.hidden)
            // Centered when every tool fits, as in a tall iPad window.
            .defaultScrollAnchor(.center, for: .alignment)
            .frame(maxWidth: 700)
            .frame(height: toolRowHeight)
            .frame(maxWidth: .infinity)
        }

        private var canvas: some View {
            GeometryReader { geometry in
                let size = geometry.size
                let margin = canvasState.isCropToolActive ? Self.cropHandleMargin : 0
                let layout = paneLayout(size)
                Group {
                    if layout.isSplit {
                        HStack(spacing: ReviewPaneLayout.paneSpacing) {
                            comparisonSurface(
                                viewModel.originalPreviewSurface, label: "Original",
                                paneSize: layout.paneSize)
                            Rectangle().fill(.primary.opacity(0.15))
                                .frame(width: ReviewPaneLayout.dividerWidth)
                            comparisonSurface(
                                viewModel.previewSurface, label: "Edited",
                                paneSize: layout.paneSize)
                        }
                    } else {
                        PreviewSurfaceView(
                            surface: viewModel.previewSurface,
                            navigation: canvasState.navigation,
                            viewportSize: CGSize(
                                width: max(0, size.width - 2 * margin),
                                height: max(0, size.height - 2 * margin)),
                            onDrawableSizeChange: { viewModel.updatePreviewBackingSize($0) },
                            onCanvasGeometryChange: { viewModel.updateCanvasBackingSize($0) },
                            viewSpaceRotationAngle: canvasState.cropViewSpaceRotationAngle,
                            ignoresHits: canvasState.isCropToolActive,
                            reduceMotion: reduceMotion
                        )
                    }
                }
                .padding(margin)
                .overlay {
                    ZStack {
                        if canvasState.isCropToolActive, showsCanvas {
                            cropOverlay
                        } else {
                            loadingState
                        }
                        WhiteBalanceLoupeOverlay(
                            state: viewModel.whiteBalance, viewportSize: size)
                        if showsMaskOverlays(in: layout) {
                            maskOverlays
                        }
                    }
                }
                .contentShape(Rectangle())
                .simultaneousGesture(
                    pinchGesture(in: layout), isEnabled: canvasGesturesEnabled(in: layout)
                )
                .simultaneousGesture(
                    dragGesture(in: layout), isEnabled: canvasGesturesEnabled(in: layout)
                )
                .simultaneousGesture(
                    SpatialTapGesture()
                        .onEnded { value in
                            if let channel = viewModel.mixerChannel(
                                at: layout.panePoint(for: value.location),
                                viewportSize: layout.paneSize) {
                                colorState.channel = channel
                            }
                        },
                    isEnabled: picksMixerColor && canvasGesturesEnabled(in: layout)
                )
                .simultaneousGesture(
                    SpatialTapGesture(count: 2)
                        .onEnded { value in zoomCanvas(at: value.location, in: layout) },
                    isEnabled: !samplesMaskColor && canvasGesturesEnabled(in: layout)
                )
                // A double tap still zooms, so it must be ruled out before a tap adds a color.
                .simultaneousGesture(
                    SpatialTapGesture(count: 2)
                        .exclusively(before: SpatialTapGesture())
                        .onEnded { value in
                            switch value {
                            case .first(let tap): zoomCanvas(at: tap.location, in: layout)
                            case .second(let tap): sampleMaskColor(at: tap.location, in: layout)
                            }
                        },
                    isEnabled: samplesMaskColor && canvasGesturesEnabled(in: layout)
                )
                .onAppear {
                    viewportSize = size
                }
                .onChange(of: size) { _, newSize in
                    viewportSize = newSize
                }
            }
            // Gesture state also resets when the system cancels a gesture, which reports no end.
            .onChange(of: isPinchActive) { _, active in
                guard !active else { return }
                arbiter.pinchEnded()
                if !isDragActive { finishCanvasInteraction() }
            }
            .onChange(of: isDragActive) { _, active in
                if !active, !isPinchActive { finishCanvasInteraction() }
            }
            .onDisappear { finishCanvasInteraction() }
            .navigationBarBackButtonHidden(true)
            // In Crop the canvas is only a container, so VoiceOver reaches the crop frame.
            .accessibilityElement(children: canvasState.isCropToolActive ? .contain : .ignore)
            .accessibilityIdentifier(
                stage == .review ? "mobile-photo-review" : "mobile-photo-editor"
            )
            .accessibilityLabel(
                canvasState.isCropToolActive
                    ? "Crop canvas"
                    : stage == .review ? "Photo review canvas" : "Photo editing canvas"
            )
            .accessibilityValue(canvasAccessibilityValue)
            // Crop turns zooming and swiping off.
            .accessibilityHint(
                canvasState.isCropToolActive
                    ? "" : "Pinch to zoom, double tap to fit or inspect, and swipe between photos"
            )
            .accessibilityActions {
                if !canvasState.isCropToolActive {
                    Button("Previous Photo") { moveSelection(by: -1) }
                    Button("Next Photo") { moveSelection(by: 1) }
                    Button("Fit Photo") { viewModel.fitCanvas() }
                    Button("Inspect Photo") {
                        guard imageExtent.width > 0, imageExtent.height > 0 else { return }
                        viewModel.toggleCanvasZoom(
                            at: CGPoint(x: viewportSize.width / 2, y: viewportSize.height / 2),
                            viewportSize: viewportSize)
                    }
                }
            }
        }

        private func zoomCanvas(at location: CGPoint, in layout: ReviewPaneLayout) {
            guard !canvasState.isCropToolActive, !viewModel.whiteBalance.isSampling,
                imageExtent.width > 0, imageExtent.height > 0
            else { return }
            viewModel.toggleCanvasZoom(
                at: layout.panePoint(for: location), viewportSize: layout.paneSize)
        }

        /// A selected color part takes taps on the photo as samples.
        private var samplesMaskColor: Bool {
            stage == .edit && tool == .masks && !canvasState.isCropToolActive && !showsOriginal
                && maskState.colorSamplingPart(in: viewModel) != nil
        }

        private func sampleMaskColor(at location: CGPoint, in layout: ReviewPaneLayout) {
            let point = layout.panePoint(for: location)
            let size = layout.paneSize
            let scale = displayScale
            Task {
                await maskState.sampleColor(
                    at: point, viewportSize: size, backingScale: scale, in: viewModel)
            }
        }

        private var picksMixerColor: Bool {
            stage == .edit && tool == .color && colorState.tab == .mixer
                && !canvasState.isCropToolActive && !viewModel.whiteBalance.isSampling
                && !showsOriginal
        }

        private var showsRetouch: Bool {
            stage == .edit && tool == .retouch && showsCanvas && !canvasState.isCropToolActive
                && !showsOriginal && viewModel.sourceSize != .zero
        }

        /// The circles and their touch surface, laid over the canvas in the canvas's coordinates.
        @ViewBuilder
        private var retouchLayer: some View {
            if showsRetouch {
                GeometryReader { proxy in
                    let geometry = RetouchCircleGeometry(
                        sourceSize: viewModel.sourceSize,
                        mapping: GeometryPointMapping(
                            sourceSize: viewModel.sourceSize,
                            rotation: viewModel.document.rotation, crop: viewModel.document.crop),
                        navigation: canvasState.navigation, viewportSize: proxy.size,
                        backingScale: displayScale)
                    ZStack {
                        RetouchTouchSurface(viewModel: viewModel, geometry: geometry)
                        RetouchCircles(viewModel: viewModel, geometry: geometry)
                    }
                }
                .clipped()
            }
        }

        /// The selection's actions, or a hint, over the photo. A wide panel holds its own.
        @ViewBuilder
        private var retouchSelection: some View {
            let workflow = viewModel.retouchWorkflow
            let hasSelection = viewModel.retouchInteractionState.editsEyes
                ? workflow.selectedEye != nil : workflow.selectedSpot != nil
            if hasSelection {
                RetouchSelectionActions(viewModel: viewModel, state: retouchState)
            } else {
                RetouchHint(viewModel: viewModel, offersPencilOnly: true)
            }
        }

        /// Painting works for as long as Retouch is open.
        private func updateRetouchArming() {
            let arms = stage == .edit && tool == .retouch && !canvasState.isCropToolActive
            guard arms != viewModel.retouchInteractionState.isArmed else { return }
            viewModel.retouchWorkflow.setArmed(arms)
        }

        private func showsMaskOverlays(in layout: ReviewPaneLayout) -> Bool {
            stage == .edit && tool == .masks && showsCanvas && !layout.isSplit
                && !canvasState.isCropToolActive && !showsOriginal
        }

        /// The mask canvas, and with it the pointer surface, mounts only while there is a mask to
        /// show or paint on. `PreviewView` applies the same conditions on the Mac.
        private var mountsMaskCanvas: Bool {
            viewModel.isMaskingWorkspaceActive && viewModel.sourceSize != .zero
                && (maskingState.showOverlay || maskingState.overlayPreviewTarget != nil)
                && (maskingState.selectedLayerID != nil || maskingState.hasDraft
                    // A gradient tool draws a new mask by dragging, so it needs no selection.
                    || maskingState.activeTool == .linear || maskingState.activeTool == .radial
                    || maskingState.overlayPreviewTarget != nil)
        }

        @ViewBuilder
        private var maskOverlays: some View {
            if viewModel.isMaskingWorkspaceActive, viewModel.sourceSize != .zero {
                MaskDiscoveryOverlay(
                    state: viewModel.maskingWorkflow.discoveryState,
                    loadPixels: { [analysis = viewModel.photoAnalysisCoordinator] reference in
                        await analysis.pixels(for: reference)
                    },
                    mapping: GeometryPointMapping(
                        sourceSize: viewModel.maskingSource?.nativeExtent ?? viewModel.sourceSize,
                        rotation: viewModel.document.rotation,
                        crop: viewModel.document.crop),
                    navigation: canvasState.navigation,
                    backingScale: displayScale,
                    reduceMotion: reduceMotion
                )

                if mountsMaskCanvas {
                    MaskCanvasOverlay(
                        viewModel: viewModel,
                        maskingState: maskingState,
                        sourceSize: GeometryPointMapping(
                            sourceSize: viewModel.maskingSource?.nativeExtent
                                ?? viewModel.sourceSize,
                            rotation: viewModel.document.rotation,
                            crop: viewModel.document.crop
                        ).outputSize,
                        crop: viewModel.document.crop,
                        navigation: canvasState.navigation,
                        backingScale: displayScale
                    )
                    // Selection leaves the canvas to navigation, as on the Mac.
                    .allowsHitTesting(maskingState.activeTool != .selection)
                }
            }
        }

        /// A mask tool's pointer surface sends pan and zoom itself, and the SwiftUI gestures would
        /// otherwise take the touch away from the stroke. A mask tool with no mounted surface (hidden overlay, no selected mask) leaves navigation to the canvas.
        private func canvasGesturesEnabled(in layout: ReviewPaneLayout) -> Bool {
            !canvasState.isCropToolActive
                && !(showsMaskOverlays(in: layout) && mountsMaskCanvas
                    && maskingState.activeTool != .selection)
        }

        private func updateMaskingWorkspace() {
            guard stage == .edit, tool == .masks else {
                viewModel.cancelMaskGesture()
                viewModel.closeMaskingWorkspace()
                return
            }
            if !viewModel.isLoading, viewModel.maskingSource != nil {
                viewModel.openMaskingWorkspace()
            }
        }

        private func comparisonSurface(
            _ surface: PreviewSurface, label: String, paneSize: CGSize
        ) -> some View {
            // Side by side is a Review presentation, so there is never a crop margin or overlay.
            ComparisonPanel(label: label) {
                PreviewSurfaceView(
                    surface: surface,
                    navigation: canvasState.navigation,
                    viewportSize: paneSize,
                    onDrawableSizeChange: { viewModel.updatePreviewBackingSize($0) },
                    onCanvasGeometryChange: { viewModel.updateCanvasBackingSize($0) },
                    reduceMotion: reduceMotion
                )
            }
        }

        /// Covers the drawable whenever its pixels do not belong to a presentable photo.
        @ViewBuilder
        private var loadingState: some View {
            if !showsCanvas {
                ZStack {
                    KromoraTheme.canvasBackground
                    if isPreviewLoading {
                        ProgressView()
                    } else if viewModel.previewState == .failed {
                        ContentUnavailableView(
                            "Photo Unavailable", systemImage: "exclamationmark.triangle")
                    }
                }
            } else if viewModel.isNavigationLoading || viewModel.previewSurface.image == nil {
                ProgressView()
                    .controlSize(.small)
                    .padding(7)
                    .background(.regularMaterial, in: Circle())
                    .padding(14)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
        }

        private var cropOverlay: some View {
            CropOverlayView(
                normalizedRect: canvasState.cropDraft ?? CropAdjustments.unitRect,
                imageSize: viewModel.cropSourceSize,
                sourceImageSize: viewModel.sourceSize,
                aspectRatio: canvasState.cropAspectRatio,
                orientation: canvasState.cropOrientation,
                straightenAngle: canvasState.cropStraightenAngle,
                pixelAspectRatio: canvasState.cropPixelAspectRatio,
                onChange: viewModel.updateCropDraft
            )
            .padding(Self.cropHandleMargin)
            .contentShape(Rectangle())
            .modifier(CropFrameAccessibility(viewModel: viewModel))
            .accessibilityIdentifier("mobile-crop-overlay")
        }

        private func beginCanvasInteraction() {
            guard !isCanvasInteracting else { return }
            isCanvasInteracting = true
            viewModel.beginCanvasInteraction()
        }

        private func finishCanvasInteraction() {
            guard isCanvasInteracting else { return }
            isCanvasInteracting = false
            viewModel.endCanvasInteraction()
        }

        private func pinchGesture(in layout: ReviewPaneLayout) -> some Gesture {
            MagnifyGesture()
                .updating($isPinchActive) { _, active, _ in active = true }
                .onChanged { value in
                    let factor = arbiter.pinchChanged(magnification: value.magnification)
                    guard imageExtent.width > 0, imageExtent.height > 0 else { return }
                    beginCanvasInteraction()
                    let anchor = CGPoint(
                        x: value.startAnchor.x * layout.canvasSize.width,
                        y: value.startAnchor.y * layout.canvasSize.height
                    )
                    viewModel.zoomCanvas(
                        by: factor, at: layout.panePoint(for: anchor),
                        viewportSize: layout.paneSize)
                }
                .onEnded { _ in arbiter.pinchEnded() }
        }

        private func dragGesture(in layout: ReviewPaneLayout) -> some Gesture {
            // Sampling places a point on touch down. Panning and swiping keep a slop, so a tap
            // does not start a canvas interaction.
            DragGesture(minimumDistance: viewModel.whiteBalance.isSampling ? 0 : 4)
                .updating($isDragActive) { _, active, _ in active = true }
                .onChanged { value in
                    if viewModel.whiteBalance.isSampling {
                        guard !isPinchActive else { return }
                        viewModel.updateWhiteBalanceSample(
                            at: layout.panePoint(for: value.location),
                            viewportSize: layout.paneSize,
                            commit: false)
                        return
                    }
                    let delta = arbiter.dragChanged(
                        start: value.startLocation, translation: value.translation,
                        zoom: canvasState.navigation.zoom)
                    guard let delta, imageExtent.width > 0, imageExtent.height > 0 else { return }
                    beginCanvasInteraction()
                    viewModel.panCanvas(by: delta, viewportSize: layout.paneSize)
                }
                .onEnded { value in
                    guard !viewModel.whiteBalance.isSampling else { return }
                    let step = arbiter.dragEnded(
                        translation: value.translation, zoom: canvasState.navigation.zoom,
                        swipeAllowed: true)
                    if let step { moveSelection(by: step) }
                }
        }

        /// Steps through the shared filtered ordering, which also faults in the next library page.
        private func moveSelection(by offset: Int) {
            if offset > 0 {
                viewModel.selectNextImage()
            } else {
                viewModel.selectPreviousImage()
            }
        }
    }

    /// Reports how long a button is held. A drag off the button, or a cancelled touch, releases it.
    private struct HoldButtonStyle: ButtonStyle {
        let onHoldChange: (Bool) -> Void

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .onChange(of: configuration.isPressed) { _, isPressed in onHoldChange(isPressed) }
        }
    }

    /// Explicit exit from white-balance sampling. It is its own view so that the pointer-rate sample
    /// point invalidates these two buttons and not the whole editor.
    private struct WhiteBalanceSampleBar: View {
        let viewModel: AppViewModel

        var body: some View {
            HStack {
                Button("Cancel", systemImage: "xmark") { viewModel.cancelWhiteBalanceSampling() }
                    .accessibilityIdentifier("white-balance-sample-cancel")
                    .accessibilityHint("Keep the current white balance")
                Spacer()
                Button("Done", systemImage: "checkmark") { viewModel.commitWhiteBalanceSampling() }
                    .buttonStyle(.borderedProminent)
                    .disabled(viewModel.whiteBalance.samplerPoint == nil)
                    .accessibilityIdentifier("white-balance-sample-done")
                    .accessibilityHint("Apply the sampled white balance as one edit")
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
            .background(.bar)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("White balance sample controls")
        }
    }

#endif
