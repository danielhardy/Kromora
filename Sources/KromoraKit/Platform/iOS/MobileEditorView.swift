#if os(iOS)
    import SwiftUI
    import UIKit

    /// The editor over the one active document and preview owned by AppViewModel.
    @MainActor
    struct MobileEditorView: View {
        let viewModel: AppViewModel
        let workspace: MobileWorkspaceModel
        let onBack: () -> Void
        @State private var curveState = ToneCurvePanelState()
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.displayScale) private var displayScale
        @Environment(\.scenePhase) private var scenePhase
        @Environment(\.horizontalSizeClass) private var horizontalSizeClass
        @State private var arbiter = CanvasTouchArbiter()
        @State private var isCanvasInteracting = false
        @State private var viewportSize = CGSize.zero
        /// The bottom of what the keyboard leaves in view, and of the stacked controls.
        @State private var visibleBottom = CGFloat.infinity
        @State private var controlsBottom: CGFloat = 0
        @State private var isInfoPresented: Bool
        /// The Library's Info opened the editor only to show this, so closing it goes back.
        @State private var returnsAfterInformation: Bool
        @State private var tool: EditorTool = .light
        /// The controls are slid away and the photo has the screen. Everything they return to is
        /// held by this view, so hiding them loses nothing.
        @State private var isFullScreen = false
        /// The open mask, its selected part and its sheet, which rotation and resizing keep.
        @State private var maskState = MaskEditorState()
        @State private var selectedAdjustments: [EditorTool: String] = [:]
        @State private var colorState = ColorToolState()
        @State private var retouchState = RetouchPanelState()
        /// The tool whose full panel is open in a sheet.
        @State private var detailTool: EditorTool?
        /// The bottom tools, which grow with the text in them.
        @ScaledMetric(relativeTo: .caption) private var toolRowHeight: CGFloat = 60
        @State private var exportPresentation: ExportPresentation?
        @State private var comparison = ReviewComparison()
        @GestureState private var isPinchActive = false
        @GestureState private var isDragActive = false
        @GestureState private var holdPhase = CanvasHoldPhase.idle
        /// The photo under the finger at touch down, the only one its hold may apply to.
        @State private var pressedAssetID: PhotoAssetID?
        #if DEBUG
            /// A UI test cannot read the canvas while it is pressing, so holds are counted.
            @State private var originalHoldCount = 0
        #endif

        private enum CanvasHoldPhase {
            case idle, pressing, holding
        }

        /// Room for the corner handles. The photo and the crop overlay take the same inset, which
        /// keeps the frame registered with the pixels it crops.
        private static let cropHandleMargin: CGFloat = 12
        /// The dial and item row under a value's readout, less some room above the keyboard.
        private static let belowReadoutHeight: CGFloat = 80

        init(
            viewModel: AppViewModel, workspace: MobileWorkspaceModel,
            onBack: @escaping () -> Void
        ) {
            self.viewModel = viewModel
            self.workspace = workspace
            self.onBack = onBack
            _isInfoPresented = State(initialValue: workspace.editorShowsInformation)
            _returnsAfterInformation = State(initialValue: workspace.editorShowsInformation)
        }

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
            let editsOnCanvas =
                canvasState.isCropToolActive
                || tool == .masks || tool == .retouch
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
            let presentation = isFullScreen ? "\(frames), Full screen" : frames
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
                        presentation,
                        "asset \(assetID)",
                        "revision \(viewModel.editedThumbnailDocumentRevision(for: assetID))",
                        "mask strokes \(maskStrokeCount)",
                        "exposure \(viewModel.document.light.exposure)",
                        "saved edit \(viewModel.durableCurrentEditRevision)",
                        "original holds \(originalHoldCount)",
                        zoom,
                    ].joined(separator: ", ")
                }
            #endif
            return "\(photoName), \(presentation), \(zoom)"
        }

        var body: some View {
            GeometryReader { geometry in
                let layout = EditorWindowLayout(size: geometry.size)
                // Where the window has a column for it, information takes that instead of a sheet.
                let docksInformation = layout.arrangement != .stacked
                let histogramDemand = HistogramDemand(
                    showsEditor: true,
                    showsInformation: isInfoPresented,
                    isInBackground: scenePhase == .background)
                editor(size: geometry.size, layout: layout)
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
                    .modifier(
                        MobileMaskSheet(
                            viewModel: viewModel, state: maskState,
                            isShown: tool == .masks
                                && layout.arrangement == .stacked && !canvasState.isCropToolActive)
                    )
                    .onChange(
                        of: viewModel.document.localAdjustments.flatMap(\.components).map(\.id)
                    ) {
                        maskState.adoptNewParts(in: viewModel)
                    }
                    // Rotating into a docked layout dismisses the sheet without closing information.
                    .sheet(
                        isPresented: Binding(
                            get: { isInfoPresented && !docksInformation },
                            set: { if !$0 && !docksInformation { closeInformation() } }
                        )
                    ) {
                        photoInformation(onClose: closeInformation)
                            .presentationDetents([.medium, .large])
                            // Solid, so the small secondary text keeps its contrast over any photo.
                            .presentationBackground(KromoraTheme.inspectorChrome)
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
                    .onChange(of: workspace.editorRequest, initial: true) { _, request in
                        perform(request)
                    }
                    // Information docked in a column leaves the photo in reach; a sheet does not.
                    .onChange(
                        of: isCoveredBySheet || (isInfoPresented && !docksInformation),
                        initial: true
                    ) { _, isCovered in
                        workspace.editorIsCovered = isCovered
                    }
                    .onChange(of: tool) {
                        viewModel.autoLook.dismissAutoResult()
                        comparison.endHold(in: viewModel)
                        viewModel.cancelWhiteBalanceSampling()
                        updateMaskingWorkspace()
                        updateRetouchArming()
                    }
                    .onChange(of: scenePhase) { _, phase in
                        if phase != .active { comparison.endHold(in: viewModel) }
                    }
                    // Crop disarms the brush, and Retouch takes it up again afterwards.
                    .onChange(of: canvasState.isCropToolActive) {
                        viewModel.autoLook.dismissAutoResult()
                        comparison.endHold(in: viewModel)
                        updateRetouchArming()
                    }
                    .onChange(of: colorState.tab) {
                        viewModel.autoLook.dismissAutoResult()
                        viewModel.cancelWhiteBalanceSampling()
                    }
                    .onChange(of: curveState.tab) { viewModel.autoLook.dismissAutoResult() }
                    // Sampling needs the photo, which the sheet covers.
                    .onChange(of: viewModel.whiteBalance.isSampling) { _, isSampling in
                        if isSampling { detailTool = nil }
                    }
                    // A keyboard command can open a tool that needs its controls.
                    .modifier(LeaveFullScreen(isAllowed: allowsFullScreen) { setFullScreen(false) })
                    .onChange(of: viewModel.activeAssetID) { _, _ in
                        viewModel.autoLook.dismissAutoResult()
                        comparison.endHold(in: viewModel)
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
                        workspace.editorIsCovered = false
                        workspace.editorRequest = nil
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
            // Outside that, the frame still ends where the keyboard begins.
            .onGeometryChange(for: CGFloat.self) {
                $0.frame(in: .global).maxY
            } action: {
                // A sheet's keyboard is not the editor's, and redrawing under it drops its focus.
                if !isCoveredBySheet { visibleBottom = $0 }
            }
        }

        /// What a keyboard command asks of state only this view holds.
        private func perform(_ request: MobileWorkspaceModel.EditorRequest?) {
            guard let request else { return }
            workspace.editorRequest = nil
            switch request {
            case .openRetouch:
                tool = .retouch
            case .closeCanvasTool:
                if tool == .masks || tool == .retouch { tool = .light }
            case .export:
                presentExport()
            case .toggleInformation:
                // Full screen hides information, so asking for it there brings it back.
                if isFullScreen {
                    setFullScreen(false)
                    isInfoPresented = true
                } else {
                    isInfoPresented.toggle()
                }
                returnsAfterInformation = false
            }
        }

        private func presentExport() {
            // Capture before the sheet suspends this view. Later selection, edits or Looks
            // cannot alter the admitted render.
            exportPresentation = viewModel.exportSingleRequest.map(ExportPresentation.init)
        }

        private var isCoveredBySheet: Bool {
            detailTool != nil || exportPresentation != nil || viewModel.lookSave.isSheetPresented
        }

        private var lookSaveSheet: some View {
            // Full height: a medium detent truncates the omitted-edits warning.
            LookSaveSheet(coordinator: viewModel.lookSave)
                .presentationDetents([.large])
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
                    if cropping {
                        if !side { cropActionBar }
                    } else if !isFullScreen {
                        editorHeader(showsHistogram: !wide)
                            .transition(chromeTransition(.top))
                    }
                    canvas.frame(maxWidth: .infinity, maxHeight: .infinity)
                        // Sliding the controls away is motion enough; this keeps the photo still.
                        .transaction { if reduceMotion { $0.animation = nil } }
                        .overlay(alignment: .top) {
                            EditorAutoStatus(viewModel: viewModel).padding(8)
                        }
                        // Above the canvas and its gestures, so painting never moves the photo.
                        .overlay { retouchLayer }
                        .overlay(alignment: .bottom) {
                            if !wide && showsRetouch {
                                retouchSelection.padding(8)
                            }
                        }
                        // Outside the canvas and its gestures, so curve touches never pan or zoom.
                        .overlay(alignment: .bottom) {
                            if !side && showsCurveOverlay && !isFullScreen {
                                ToneCurveGraph(
                                    viewModel: viewModel, state: curveState, drawsScrim: true
                                )
                                .frame(maxWidth: curveOverlaySide, maxHeight: curveOverlaySide)
                            }
                        }
                        .overlay(alignment: .bottomTrailing) {
                            if !side && !cropping && tool == .masks
                                && !viewModel.visibleMaskLayers.isEmpty
                            {
                                MaskOverlayToggle(viewModel: viewModel, showsTitle: true)
                                    .padding(8)
                            }
                        }
                    if wide && !cropping && !isFullScreen {
                        filmstrip
                            .transition(chromeTransition(.bottom))
                    }
                    if !side && !isFullScreen {
                        VStack(spacing: 0) {
                            editorControls(height: controlsHeight + (cropping ? toolRowHeight : 0))
                                .frame(maxWidth: 700)
                                .frame(maxWidth: .infinity)
                                // Raised over the photo while a value is typed, so the editor
                                // keeps its arrangement and the open field stays. Only the readout
                                // has to clear the keyboard, which leaves more of the photo in view.
                                .background(KromoraTheme.canvasBackground)
                                .offset(
                                    y: -max(
                                        0,
                                        controlsBottom - visibleBottom - Self.belowReadoutHeight)
                                )
                                .onGeometryChange(for: CGFloat.self) {
                                    $0.frame(in: .global).maxY
                                } action: {
                                    controlsBottom = $0
                                }
                                .zIndex(1)
                            if !cropping {
                                editorToolStrip(.horizontal)
                                    .frame(maxWidth: 700)
                                    .frame(height: toolRowHeight)
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .zIndex(1)
                        .transition(chromeTransition(.bottom))
                    }
                }
                if side && !isFullScreen {
                    HStack(spacing: 0) {
                        VStack(spacing: 0) {
                            if cropping {
                                cropActionBar
                                ScrollView {
                                    CropControls(viewModel: viewModel, wraps: true)
                                        .padding(.horizontal, 12)
                                }
                                .scrollBounceBehavior(.basedOnSize)
                                .accessibilityIdentifier("mobile-crop-workspace")
                            } else if isInfoPresented {
                                photoInformation(onClose: closeInformation)
                            } else if wide {
                                sidePanel
                            } else {
                                editorControls(height: max(140, size.height), alignment: .top)
                            }
                        }
                        .frame(width: wide ? 300 : min(300, size.width * 0.36))
                        if !cropping {
                            editorToolStrip(.vertical, columnWidth: wide ? 72 : 68)
                        }
                    }
                    .transition(chromeTransition(.trailing))
                }
            }
            // The editor's rows have fixed heights under a photo that must not move, so its text
            // stops growing where they still fit. Sheets, Info and Settings follow every size.
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .toolbar(.hidden, for: .navigationBar)
            .statusBarHidden(isFullScreen)
            .persistentSystemOverlays(isFullScreen ? .hidden : .automatic)
        }

        /// The bar and the header move clear of an iPad window's controls, which sit in the top
        /// leading corner and would cover Cancel or Library.
        private var cropActionBar: some View {
            CropActionBar(viewModel: viewModel)
                .containerCornerOffset(.leading, sizeToFit: true)
        }

        private func chromeTransition(_ edge: Edge) -> AnyTransition {
            reduceMotion ? .opacity : .move(edge: edge).combined(with: .opacity)
        }

        /// Crop, masks, retouch and white balance sampling work on the photo with their controls.
        private var allowsFullScreen: Bool {
            tool != .masks && tool != .retouch && !canvasState.isCropToolActive
                && !viewModel.whiteBalance.isSampling
        }

        /// Entering and leaving both fit the whole photo. Neither touches the edit.
        private func setFullScreen(_ fullScreen: Bool) {
            guard fullScreen != isFullScreen else { return }
            withAnimation(.easeInOut(duration: 0.25)) { isFullScreen = fullScreen }
            viewModel.fitCanvas()
        }

        private func photoInformation(onClose: @escaping () -> Void) -> some View {
            PhotoInfoView(viewModel: viewModel, histogramHeight: 118, onClose: onClose)
        }

        private func closeInformation() {
            isInfoPresented = false
            if returnsAfterInformation { onBack() }
        }

        private var sidePanel: some View {
            let showInformation = { isInfoPresented = true }
            return EditorSidePanel(
                histogram: viewModel.info.histogram,
                isHistogramLoading: viewModel.info.isHistogramLoading,
                showInformation: showInformation
            ) {
                if tool == .light && curveState.tab == .curve {
                    lightTabs(showsVisibility: false)
                    panelCurve(maxSide: .infinity)
                } else if tool == .color && colorState.tab != .basic {
                    colorTabs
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
                    LookEditorControls(
                        viewModel: viewModel, layout: .grid(columns: 3),
                        showMore: { detailTool = .looks })
                } else if tool == .masks {
                    MaskEditorControls(
                        viewModel: viewModel, state: maskState, layout: .panel,
                        offersPencilOnly: true
                    )
                    .id(viewModel.activeAssetID)
                } else if tool == .retouch {
                    RetouchControls(
                        viewModel: viewModel, state: retouchState, layout: .list,
                        offersPencilOnly: true
                    )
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

        private func editorToolStrip(_ axis: Axis, columnWidth: CGFloat = 72) -> some View {
            EditorToolStrip(axis: axis, selection: tool, columnWidth: columnWidth) { item in
                isInfoPresented = false
                returnsAfterInformation = false
                if item == .crop {
                    viewModel.cancelWhiteBalanceSampling()
                    viewModel.beginCrop()
                } else {
                    tool = item
                }
            }
        }

        private func editorHeader(showsHistogram: Bool) -> some View {
            HStack(spacing: 4) {
                headerButton("Library", systemImage: "chevron.backward", action: onBack)
                    .accessibilityHint("Returns to the Library with your selection preserved")
                headerButton("Undo", systemImage: "arrow.uturn.backward") { viewModel.undo() }
                    .disabled(!viewModel.canUndo)
                    .accessibilityIdentifier("mobile-edit-undo")
                headerButton("Redo", systemImage: "arrow.uturn.forward") { viewModel.redo() }
                    .disabled(!viewModel.canRedo)
                    .accessibilityIdentifier("mobile-edit-redo")
                Spacer(minLength: 0)
                if showsHistogram {
                    EditorHistogram(
                        histogram: viewModel.info.histogram,
                        isLoading: viewModel.info.isHistogramLoading,
                        height: 34,
                        showInformation: { isInfoPresented = true }
                    )
                    .frame(maxWidth: 128)
                }
                Spacer(minLength: 0)
                compareButton
                    .contextMenu {
                        if canSplit {
                            Button("Side by Side", systemImage: "rectangle.split.2x1") {
                                comparison.toggleSideBySide(in: viewModel)
                            }
                        }
                    }
                shareMenu
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 8)
            .containerCornerOffset(.leading, sizeToFit: true)
        }

        private var canSplit: Bool {
            viewportSize.width
                >= ReviewPaneLayout.minimumSideBySideWidth(
                    isRegularSizeClass: horizontalSizeClass == .regular)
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
                    .pointerHighlight()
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
                    .pointerHighlight()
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
                    presentExport()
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
                    .pointerHighlight()
            }
            .accessibilityLabel("Share")
            .accessibilityIdentifier("mobile-editor-share")
        }

        /// Everything between the photo and the tools. Its height is fixed, and what arrives while
        /// editing (sampling) shares it rather than pushing the photo.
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
                                        // A short window keeps room for the controls under it.
                                        panelCurve(maxSide: 220)
                                    } else {
                                        ToneCurveControls(viewModel: viewModel, state: curveState)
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
                                            height - (colorState.tab == .mixer && !isSide ? 66 : 48)
                                        ),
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
                                LookEditorControls(
                                    viewModel: viewModel, showMore: { detailTool = .looks }
                                )
                                .id(viewModel.activeAssetID)
                            }
                            .frame(minHeight: height, alignment: alignment)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                    case .masks:
                        VStack(spacing: 4) {
                            MaskEditorControls(
                                viewModel: viewModel, state: maskState,
                                layout: alignment == .top ? .column : .stacked,
                                offersPencilOnly: true
                            )
                            .id(viewModel.activeAssetID)
                        }
                    case .retouch:
                        // Scrolls only where a short window cannot hold the dial and its row.
                        ScrollView {
                            VStack(spacing: 4) {
                                RetouchControls(
                                    viewModel: viewModel, state: retouchState,
                                    offersPencilOnly: true
                                )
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
                    ColorMixerEditor(viewModel: viewModel, state: colorState, wraps: isSide)
                    if isSide { ColorMixerHint() }
                }
            case .grading:
                VStack(spacing: 4) {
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

        /// The square curve over a stacked photo, larger where the window has room.
        private var curveOverlaySide: CGFloat { horizontalSizeClass == .regular ? 360 : 280 }

        /// The curve in a side column, above its controls.
        private func panelCurve(maxSide: CGFloat) -> some View {
            VStack(spacing: 4) {
                ToneCurveGraph(viewModel: viewModel, state: curveState)
                    .frame(maxWidth: maxSide, maxHeight: maxSide)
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
        private func detailSheet(_ item: EditorTool) -> some View {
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
                    holdGesture, isEnabled: holdsOriginal(in: layout)
                )
                .simultaneousGesture(
                    SpatialTapGesture(count: 2)
                        .onEnded { value in doubleTapCanvas(at: value.location, in: layout) },
                    isEnabled: !takesSingleTaps && canvasGesturesEnabled(in: layout)
                )
                // A double tap must be ruled out before a tap adds or picks a color.
                .simultaneousGesture(
                    SpatialTapGesture(count: 2)
                        .exclusively(before: SpatialTapGesture())
                        .onEnded { value in
                            switch value {
                            case .first(let tap): doubleTapCanvas(at: tap.location, in: layout)
                            case .second(let tap): singleTapCanvas(at: tap.location, in: layout)
                            }
                        },
                    isEnabled: takesSingleTaps && canvasGesturesEnabled(in: layout)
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
                // A second finger that pinches takes the touch back from the hold.
                guard !active else { return comparison.endHold(in: viewModel) }
                arbiter.pinchEnded()
                if !isDragActive { finishCanvasInteraction() }
            }
            .onChange(of: isDragActive) { _, active in
                if !active, !isPinchActive { finishCanvasInteraction() }
            }
            .onChange(of: holdPhase) { _, phase in holdChanged(to: phase) }
            .onDisappear { finishCanvasInteraction() }
            .navigationBarBackButtonHidden(true)
            // In Crop the canvas is only a container, so VoiceOver reaches the crop frame.
            // Without its own shape the element keeps the full screen's frame after leaving it.
            .contentShape(.accessibility, Rectangle())
            .accessibilityElement(children: canvasState.isCropToolActive ? .contain : .ignore)
            .accessibilityIdentifier("mobile-photo-editor")
            .accessibilityLabel(
                canvasState.isCropToolActive ? "Crop canvas" : "Photo editing canvas"
            )
            .accessibilityValue(canvasAccessibilityValue)
            // Crop turns zooming and swiping off.
            .accessibilityHint(
                canvasState.isCropToolActive
                    ? ""
                    : "Pinch to zoom, \(doubleTapHint), and swipe between photos"
            )
            .accessibilityActions {
                if !canvasState.isCropToolActive {
                    Button("Previous Photo") { moveSelection(by: -1) }
                    Button("Next Photo") { moveSelection(by: 1) }
                    // VoiceOver cannot hold, so this toggles as the compare button does.
                    if holdsOriginal(in: paneLayout(viewportSize)),
                        viewModel.isComparisonAvailable
                    {
                        Button(showsOriginal ? "Show Edited" : "Compare with Original") {
                            comparison.toggle(in: viewModel)
                        }
                    }
                    if isFullScreen {
                        Button("Exit Full Screen") { setFullScreen(false) }
                    } else if allowsFullScreen {
                        Button("Full Screen") { setFullScreen(true) }
                    }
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

        private var doubleTapHint: String {
            if isFullScreen { return "double tap to show the controls" }
            return allowsFullScreen ? "double tap for full screen" : "double tap to fit or inspect"
        }

        /// Toggles full screen, except where a tool needs its controls; there it zooms.
        private func doubleTapCanvas(at location: CGPoint, in layout: ReviewPaneLayout) {
            if isFullScreen {
                setFullScreen(false)
            } else if !allowsFullScreen {
                zoomCanvas(at: location, in: layout)
            } else if imageExtent.width > 0, imageExtent.height > 0 {
                setFullScreen(true)
            }
        }

        private var takesSingleTaps: Bool { samplesMaskColor || picksMixerColor }

        private func singleTapCanvas(at location: CGPoint, in layout: ReviewPaneLayout) {
            if samplesMaskColor {
                sampleMaskColor(at: location, in: layout)
            } else if !arbiter.isHolding,  // A hold that ends is not a tap on the photo.
                let channel = viewModel.mixerChannel(
                    at: layout.panePoint(for: location), viewportSize: layout.paneSize)
            {
                colorState.channel = channel
            }
        }

        private func zoomCanvas(at location: CGPoint, in layout: ReviewPaneLayout) {
            guard !canvasState.isCropToolActive, !viewModel.whiteBalance.isSampling,
                imageExtent.width > 0, imageExtent.height > 0
            else { return }
            viewModel.toggleCanvasZoom(
                at: layout.panePoint(for: location), viewportSize: layout.paneSize)
        }

        /// Crop, masks, retouch and white balance sampling keep the touch for their own tools, and
        /// side-by-side already shows both frames.
        private func holdsOriginal(in layout: ReviewPaneLayout) -> Bool {
            tool != .masks && tool != .retouch && !canvasState.isCropToolActive
                && !viewModel.whiteBalance.isSampling && !layout.isSplit
        }

        /// The drag after the long press keeps the gesture alive until the finger lifts. Gesture
        /// state also resets when the system cancels the touch.
        private var holdGesture: some Gesture {
            LongPressGesture(minimumDuration: 0.4, maximumDistance: 10)
                .sequenced(before: DragGesture(minimumDistance: 0))
                .updating($holdPhase) { value, phase, _ in
                    switch value {
                    case .first(let isPressing): if isPressing { phase = .pressing }
                    case .second(let isPressed, _): if isPressed { phase = .holding }
                    }
                }
        }

        private func holdChanged(to phase: CanvasHoldPhase) {
            switch phase {
            case .pressing:
                pressedAssetID = viewModel.activeAssetID
                if !isDragActive { arbiter.dragCancelled() }
            case .holding:
                guard pressedAssetID == viewModel.activeAssetID, arbiter.holdBegan() else { return }
                comparison.beginHold(in: viewModel)
                #if DEBUG
                    if showsOriginal { originalHoldCount += 1 }
                #endif
            case .idle:
                arbiter.holdEnded()
                comparison.endHold(in: viewModel)
            }
        }

        /// A selected color part takes taps on the photo as samples.
        private var samplesMaskColor: Bool {
            tool == .masks && !canvasState.isCropToolActive && !showsOriginal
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
            tool == .color && colorState.tab == .mixer && !isFullScreen
                && !canvasState.isCropToolActive && !viewModel.whiteBalance.isSampling
                && !showsOriginal
        }

        private var showsRetouch: Bool {
            tool == .retouch && showsCanvas && !canvasState.isCropToolActive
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
            let hasSelection =
                viewModel.retouchInteractionState.editsEyes
                ? workflow.selectedEye != nil : workflow.selectedSpot != nil
            if hasSelection {
                RetouchSelectionActions(viewModel: viewModel, state: retouchState)
            } else {
                RetouchHint(viewModel: viewModel, offersPencilOnly: true)
            }
        }

        /// Painting works for as long as Retouch is open.
        private func updateRetouchArming() {
            let arms = tool == .retouch && !canvasState.isCropToolActive
            guard arms != viewModel.retouchInteractionState.isArmed else { return }
            viewModel.retouchWorkflow.setArmed(arms)
        }

        private func showsMaskOverlays(in layout: ReviewPaneLayout) -> Bool {
            tool == .masks && showsCanvas && !layout.isSplit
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
            guard tool == .masks else {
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
            // Side by side is a comparison, so there is never a crop margin or overlay.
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

    private struct LeaveFullScreen: ViewModifier {
        let isAllowed: Bool
        let leave: () -> Void

        func body(content: Content) -> some View {
            content.onChange(of: isAllowed) { _, isAllowed in
                if !isAllowed { leave() }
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

#endif
