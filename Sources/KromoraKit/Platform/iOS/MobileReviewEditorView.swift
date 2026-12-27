#if os(iOS)
    import SwiftUI
    import UIKit

    enum MobileStage: Equatable {
        case library
        case review
        case edit
    }

    private enum MobileEditPanel: String, CaseIterable, Identifiable {
        case light = "Light"
        case develop = "Develop"
        case effects = "Effects"
        case color = "Color"
        case look = "Looks"
        case masks = "Masks"
        case retouch = "Retouch"

        var id: Self { self }
    }

    /// Review and Edit share the one active document and preview owned by AppViewModel. The stage only
    /// changes navigation chrome; it never creates a second session or edit model.
    @MainActor
    struct MobileReviewEditorView: View {
        let viewModel: AppViewModel
        @Binding var stage: MobileStage
        let onBack: () -> Void
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @Environment(\.displayScale) private var displayScale
        @Environment(\.horizontalSizeClass) private var horizontalSizeClass
        @State private var arbiter = CanvasTouchArbiter()
        @State private var isCanvasInteracting = false
        @State private var viewportSize = CGSize.zero
        @State private var preferredInspectorWidth: CGFloat = 320
        @GestureState private var resizeStartWidth: CGFloat?
        @State private var isInfoPresented = false
        @State private var editPanel: MobileEditPanel = .develop
        @State private var exportPresentation: ExportPresentation?
        @State private var batchExportPresentation: BatchExportPresentation?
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
            return ReviewPaneLayout(
                canvasSize: size,
                isSplit: viewModel.isSideBySideVisible && stage == .review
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
                let workspace = ReviewWorkspaceLayout(
                    width: geometry.size.width,
                    isRegularSizeClass: horizontalSizeClass == .regular,
                    preferredInspectorWidth: preferredInspectorWidth)
                let roomy = workspace.isRegular
                // The sheet and the docked pane both show the histogram.
                let showsInformation = isInfoPresented || (roomy && stage == .review)
                // The Look browser is a lazy list, which has no height of its own inside a scroll
                // view. It gets a definite one, and the panel claims enough to show it whole.
                let browsesLooks = editPanel == .look && !canvasState.isCropToolActive
                let lookPanelHeight = min(560, geometry.size.height * 0.62)
                // One stack for both widths, so the canvas keeps its identity across a resize or
                // rotation and only the columns around it come and go.
                HStack(spacing: 0) {
                    if roomy {
                        FilmstripView(
                            collection: viewModel.collection, settings: viewModel.settings,
                            viewModel: viewModel,
                            onSelect: { index, modifiers in
                                viewModel.selectCollectionImage(at: index, modifiers: modifiers)
                            },
                            axis: .vertical
                        )
                        .frame(width: ReviewWorkspaceLayout.filmstripWidth)
                        .overlay(alignment: .trailing) { Divider() }
                    }
                    VStack(spacing: 0) {
                        canvas
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        // Below the canvas, so the controls never cover pixels and a touch on them
                        // never reaches the sampling drag.
                        if viewModel.whiteBalance.isSampling {
                            WhiteBalanceSampleBar(viewModel: viewModel)
                        }
                        if !roomy && stage == .edit {
                            compactInspector(
                                lookPanelHeight: lookPanelHeight, browsesLooks: browsesLooks)
                        }
                    }
                    if roomy {
                        inspectorResizeHandle(workspace)
                            .zIndex(1)
                        regularInspector(workspaceHeight: geometry.size.height)
                            .frame(width: workspace.inspectorWidth)
                    }
                }
                .onChange(of: showsInformation, initial: true) { _, shows in
                    viewModel.isInspectorPresented = shows
                }
                // The docked pane replaces the sheet when the window widens under it.
                .onChange(of: roomy) { _, isRoomy in
                    if isRoomy { isInfoPresented = false }
                }
                .background(KromoraTheme.canvasBackground)
                .sheet(
                    isPresented: Binding(
                        get: { viewModel.lookSave.isSheetPresented },
                        set: { if !$0 { viewModel.dismissSaveLook() } }
                    )
                ) {
                    // Full height: a medium detent truncates the omitted-edits warning.
                    LookSaveSheet(coordinator: viewModel.lookSave)
                        .presentationDetents([.large])
                }
                .modifier(SelectiveCopySheetModifier(viewModel: viewModel))
                .overlay(alignment: .bottomTrailing) {
                    if stage == .review && !roomy {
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
                    ToolbarItem(placement: .principal) {
                        Text(stage == .review ? "Review" : "Edit")
                            .font(.headline)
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
                        if stage == .review {
                            Button {
                                comparison.toggle(in: viewModel)
                            } label: {
                                Label(
                                    showsOriginal ? "Show Edited" : "Show Original",
                                    systemImage: "circle.lefthalf.filled"
                                )
                            }
                            .accessibilityIdentifier("mobile-review-before-after")
                            .accessibilityHint(
                                "Shows the original photo without changing edits")
                            Button {
                                comparison.toggleSideBySide(in: viewModel)
                            } label: {
                                Label("Side by Side", systemImage: "rectangle.split.2x1")
                            }
                            .disabled(!workspace.allowsSideBySide)
                            .accessibilityIdentifier("mobile-review-side-by-side")
                            Button("Edit Photo", systemImage: "slider.horizontal.3") {
                                stage = .edit
                            }
                        } else {
                            Menu("Edit Transfer", systemImage: "doc.on.doc") {
                                Button("Copy All Edits", systemImage: "doc.on.doc") {
                                    viewModel.copyAllEdits()
                                }
                                Button("Copy Selected Edits…", systemImage: "slider.horizontal.3") {
                                    viewModel.presentSelectiveCopyDialog()
                                }
                                Divider()
                                Button("Paste Edits", systemImage: "doc.on.clipboard") {
                                    viewModel.pasteEdits()
                                }
                                .disabled(!viewModel.canPasteEdits)
                            }
                            .accessibilityIdentifier("mobile-edit-transfer")
                            Button("Export Selection", systemImage: "square.and.arrow.down") {
                                let request = viewModel.exportTargetRequest
                                batchExportPresentation = BatchExportPresentation(request: request)
                            }
                            .disabled(
                                viewModel.isExporting
                                    || viewModel.collection.selectedAssetIDs.count < 2
                            )
                            .accessibilityIdentifier("mobile-batch-export")
                            Button("Export Photo", systemImage: "square.and.arrow.up") {
                                // Capture before the sheet suspends this view. Later selection,
                                // edits or Looks cannot alter the admitted render.
                                exportPresentation = viewModel.exportSingleRequest.map(
                                    ExportPresentation.init)
                            }
                            .disabled(viewModel.exportSingleRequest == nil || viewModel.isExporting)
                            .accessibilityIdentifier("mobile-single-image-export")
                        }
                    }
                }
                .sheet(isPresented: $isInfoPresented) {
                    ReviewInformationView(viewModel: viewModel)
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
                .sheet(item: $batchExportPresentation) { presentation in
                    MobileBatchExportSheet(
                        request: presentation.request,
                        export: viewModel.export,
                        initialFormat: viewModel.export.lastUsedFormat,
                        initialQuality: viewModel.export.lastUsedQuality,
                        initialFilenamePolicy: viewModel.export.lastUsedFilenamePolicy
                    )
                    .presentationDetents([.medium, .large])
                }
                .onChange(of: stage) {
                    comparison.dismiss(in: viewModel)
                    viewModel.cancelWhiteBalanceSampling()
                    viewModel.retouchWorkflow.setArmed(false)
                    updateMaskingWorkspace()
                }
                // Leaving Retouch disarms its brush, as choosing another tab does on the Mac.
                .onChange(of: editPanel) { previous, panel in
                    if previous == .retouch { viewModel.retouchWorkflow.setArmed(false) }
                    if panel == .retouch { viewModel.cancelWhiteBalanceSampling() }
                    updateMaskingWorkspace()
                }
                .onChange(of: viewModel.activeAssetID) { _, _ in
                    viewModel.cancelMaskGesture()
                    updateMaskingWorkspace()
                }
                .onChange(of: viewModel.isLoading) { wasLoading, isLoading in
                    if wasLoading, !isLoading { updateMaskingWorkspace() }
                }
                .onAppear { updateMaskingWorkspace() }
                .onDisappear {
                    viewModel.retouchWorkflow.setArmed(false)
                    viewModel.closeMaskingWorkspace()
                    comparison.dismiss(in: viewModel)
                    viewModel.cancelWhiteBalanceSampling()
                    viewModel.isInspectorPresented = false
                }
            }
        }

        private func compactInspector(lookPanelHeight: CGFloat, browsesLooks: Bool) -> some View {
            ScrollView {
                VStack(spacing: 0) {
                    if canvasState.isCropToolActive {
                        cropWorkspace
                    } else {
                        editTools(roomy: false)
                        editPanelPicker
                        selectedEditPanel(lookPanelHeight: lookPanelHeight)
                    }
                }
            }
            .frame(minHeight: browsesLooks ? lookPanelHeight : nil, maxHeight: 560)
            .background(.regularMaterial)
        }

        /// The docked column always runs the full height of the workspace.
        private func regularInspector(workspaceHeight: CGFloat) -> some View {
            Group {
                if stage == .review {
                    ReviewInformationView(viewModel: viewModel)
                } else {
                    ScrollView {
                        VStack(spacing: 0) {
                            if canvasState.isCropToolActive {
                                cropWorkspace
                            } else {
                                editTools(roomy: true)
                                editPanelPicker
                                selectedEditPanel(lookPanelHeight: workspaceHeight)
                            }
                        }
                    }
                    .background(.regularMaterial)
                }
            }
            .frame(maxHeight: .infinity)
        }

        @ViewBuilder
        private func selectedEditPanel(lookPanelHeight: CGFloat) -> some View {
            Group {
                switch editPanel {
                case .light:
                    LightInspectorView(viewModel: viewModel)
                case .develop:
                    DevelopInspectorView(viewModel: viewModel)
                case .effects:
                    EffectsInspectorView(viewModel: viewModel)
                case .color:
                    ColorInspectorView(viewModel: viewModel)
                case .look:
                    LookInspectorView(viewModel: viewModel)
                        .frame(height: max(320, lookPanelHeight - 150))
                case .masks:
                    MaskingWorkspace(viewModel: viewModel)
                        .frame(minHeight: 440)
                case .retouch:
                    RetouchInspectorView(viewModel: viewModel)
                }
            }
            .frame(maxWidth: .infinity, alignment: .topLeading)
            .id(viewModel.activeAssetID)
        }

        private func inspectorResizeHandle(_ workspace: ReviewWorkspaceLayout) -> some View {
            let width = workspace.inspectorWidth
            let resize = { (proposed: CGFloat) in
                preferredInspectorWidth = workspace.clampedInspectorWidth(proposed)
            }
            return Rectangle()
                .fill(.primary.opacity(0.12))
                .frame(width: ReviewWorkspaceLayout.resizeHandleWidth)
                .overlay {
                    Rectangle().fill(.clear).frame(width: 28)
                        .contentShape(Rectangle())
                        .gesture(
                            // Global space: the handle moves with the width it is changing, and
                            // gesture state also resets when the system cancels the drag.
                            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                .updating($resizeStartWidth) { _, start, _ in
                                    if start == nil { start = width }
                                }
                                .onChanged { value in
                                    resize((resizeStartWidth ?? width) - value.translation.width)
                                }
                        )
                        .accessibilityElement()
                        .accessibilityLabel("Inspector width")
                        .accessibilityValue("\(Int(width)) points")
                        .accessibilityIdentifier("mobile-inspector-resize")
                        .accessibilityAdjustableAction { direction in
                            switch direction {
                            case .increment: resize(width + 24)
                            case .decrement: resize(width - 24)
                            @unknown default: break
                            }
                        }
                }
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
                        if showsRetouchOverlay(in: layout) {
                            RetouchCanvasOverlay(
                                viewModel: viewModel,
                                state: viewModel.retouchInteractionState,
                                sourceSize: viewModel.sourceSize,
                                crop: viewModel.document.crop,
                                rotation: viewModel.document.rotation,
                                navigation: canvasState.navigation,
                                backingScale: 1
                            )
                        }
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
                    SpatialTapGesture(count: 2)
                        .onEnded { value in
                            guard !canvasState.isCropToolActive,
                                !viewModel.whiteBalance.isSampling,
                                imageExtent.width > 0, imageExtent.height > 0
                            else { return }
                            viewModel.toggleCanvasZoom(
                                at: layout.panePoint(for: value.location),
                                viewportSize: layout.paneSize)
                        },
                    isEnabled: canvasGesturesEnabled(in: layout)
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
            .accessibilityElement(children: .ignore)
            .accessibilityIdentifier(
                stage == .review ? "mobile-photo-review" : "mobile-photo-editor"
            )
            .accessibilityLabel(stage == .review ? "Photo review canvas" : "Photo editing canvas")
            .accessibilityValue(canvasAccessibilityValue)
            .accessibilityHint(
                "Pinch to zoom, double tap to fit or inspect, and swipe between photos in Review")
        }

        private func showsRetouchOverlay(in layout: ReviewPaneLayout) -> Bool {
            stage == .edit && editPanel == .retouch && showsCanvas && !layout.isSplit
                && !canvasState.isCropToolActive
        }

        private func showsMaskOverlays(in layout: ReviewPaneLayout) -> Bool {
            stage == .edit && editPanel == .masks && showsCanvas && !layout.isSplit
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

        /// An armed brush owns the canvas. Its pointer surface sends pan and zoom itself, and the
        /// SwiftUI gestures would otherwise take the touch away from the stroke. A mask tool with no
        /// mounted surface (hidden overlay, no selected mask) leaves navigation to the canvas.
        private func canvasGesturesEnabled(in layout: ReviewPaneLayout) -> Bool {
            !canvasState.isCropToolActive
                && !(showsRetouchOverlay(in: layout) && viewModel.retouchInteractionState.isArmed)
                && !(showsMaskOverlays(in: layout) && mountsMaskCanvas
                    && maskingState.activeTool != .selection)
        }

        private func updateMaskingWorkspace() {
            guard stage == .edit, editPanel == .masks else {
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

        private var cropWorkspace: some View {
            VStack(spacing: 12) {
                HStack {
                    Button("Cancel", systemImage: "xmark") { viewModel.cancelCrop() }
                        .accessibilityHint("Discard crop changes and return to Edit")
                    Spacer()
                    Button("Done", systemImage: "checkmark") { viewModel.commitCrop() }
                        .buttonStyle(.borderedProminent)
                        .accessibilityHint("Apply crop changes as one undoable edit")
                }
                .padding(.horizontal)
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
            }
            .padding(.vertical, 12)
            .accessibilityIdentifier("mobile-crop-workspace")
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
            .accessibilityIdentifier("mobile-crop-overlay")
            .accessibilityLabel("Crop frame")
            .accessibilityHint(
                "Drag inside to move or drag a corner to resize. "
                    + "Use crop controls below for precise adjustments."
            )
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
                        swipeAllowed: stage == .review)
                    if let step { moveSelection(by: step) }
                }
        }

        @ViewBuilder
        private func editTools(roomy: Bool) -> some View {
            HStack(spacing: 12) {
                // A phone has no room for four titles, and a wrapped title grows the row until
                // the panel below it is off screen. Narrow rows keep the icons and their labels.
                ViewThatFits(in: .horizontal) {
                    toolButtons
                    toolButtons.labelStyle(.iconOnly)
                }
                .layoutPriority(1)
                Spacer(minLength: 0)
                Text(photoName)
                    .lineLimit(1)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.bordered)
            .padding(.horizontal)
            .padding(.vertical, 10)
            .background(.bar)
            HStack(spacing: 12) {
                Button("Undo", systemImage: "arrow.uturn.backward") { viewModel.undo() }
                    .disabled(!viewModel.canUndo)
                    .accessibilityIdentifier("mobile-edit-undo")
                Button("Redo", systemImage: "arrow.uturn.forward") { viewModel.redo() }
                    .disabled(!viewModel.canRedo)
                    .accessibilityIdentifier("mobile-edit-redo")
                Spacer()
            }
            .buttonStyle(.bordered)
            .padding(.horizontal)
            .padding(.bottom, 8)
            if viewModel.isAutoAdjustmentInProgress {
                HStack(spacing: 10) {
                    ProgressView(value: viewModel.autoLook.autoAdjustmentProgress)
                        .accessibilityLabel("Auto adjustment progress")
                    Text(viewModel.autoAdjustmentHelp)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("mobile-auto-progress")
            } else if let feedback = autoFeedback {
                Label(feedback.message, systemImage: feedback.symbol)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .accessibilityIdentifier("mobile-auto-feedback")
            }
        }

        private var toolButtons: some View {
            HStack(spacing: 12) {
                Button("Fit", systemImage: "arrow.down.right.and.arrow.up.left") {
                    viewModel.fitCanvas()
                }
                .accessibilityHint("Fit the full photo in the canvas")
                Button("Inspect", systemImage: "plus.magnifyingglass") {
                    guard imageExtent.width > 0, imageExtent.height > 0 else { return }
                    viewModel.toggleCanvasZoom(
                        at: CGPoint(x: viewportSize.width / 2, y: viewportSize.height / 2),
                        viewportSize: viewportSize)
                }
                .accessibilityHint("Toggle between fit and inspection zoom")
                Button("Crop", systemImage: "crop.rotate") {
                    viewModel.cancelWhiteBalanceSampling()
                    viewModel.beginCrop()
                }
                .accessibilityHint("Open crop, rotate, and straighten controls")
                AutoToolbarButton(isInProgress: viewModel.isAutoAdjustmentInProgress) {
                    if viewModel.isAutoAdjustmentInProgress {
                        viewModel.cancelAutoAdjustment()
                    } else {
                        viewModel.runAutoAdjustment()
                    }
                }
                .buttonStyle(.bordered)
                .disabled(
                    !viewModel.canRunAutoAdjustment && !viewModel.isAutoAdjustmentInProgress
                )
                .accessibilityLabel(viewModel.autoLook.autoAdjustmentState.accessibilityLabel)
                .accessibilityHint(
                    viewModel.autoLook.autoAdjustmentState.accessibilityHint(
                        isAvailable: viewModel.canRunAutoAdjustment
                    )
                )
                .accessibilityIdentifier("mobile-auto-adjustment")
            }
        }

        /// What the last Auto run has to say once it is no longer running.
        private var autoFeedback: (message: String, symbol: String)? {
            let state = viewModel.autoLook.autoAdjustmentState
            switch state {
            case .failed: return (state.message, "exclamationmark.triangle")
            case .completed: return (state.message, "wand.and.stars")
            case .cancelled: return (state.message, "xmark.circle")
            case .unavailable where !viewModel.canRunAutoAdjustment:
                return (state.message, "info.circle")
            default: return nil
            }
        }

        private var editPanelPicker: some View {
            Picker("Edit controls", selection: $editPanel) {
                ForEach(MobileEditPanel.allCases) { panel in
                    Text(panel.rawValue).tag(panel)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.top, 8)
            .accessibilityIdentifier("mobile-edit-panel-picker")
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

    /// One presentation of the export sheet and the request captured when it was opened.
    private struct ExportPresentation: Identifiable {
        let id = UUID()
        let request: ExportSingleRequest
    }

    private struct BatchExportPresentation: Identifiable {
        let id = UUID()
        let request: ExportWorkflowCoordinator.BatchRequest
    }

    /// Shared batch options and per-item results. The request is captured before destination
    /// selection, and the existing coordinator owns admission, rendering, naming and cleanup.
    @MainActor
    private struct MobileBatchExportSheet: View {
        let request: ExportWorkflowCoordinator.BatchRequest
        let export: ExportCoordinator
        @Environment(\.dismiss) private var dismiss
        @State private var format: ExportFormat
        @State private var quality: Double
        @State private var colorSpace: WorkingSpace = .current
        @State private var preserveMetadata = true
        @State private var includeLocation = false
        @State private var limitSize = false
        @State private var longEdge = 2048
        @State private var appendsLook: Bool
        @State private var filenamePrefix: String
        @State private var filenameSuffix: String
        @State private var isFolderPickerPresented = false
        @State private var folder: URL?
        @State private var isRunning = false
        @State private var outcome: ExportCoordinator.BatchOutcome?
        @State private var failure: String?

        init(
            request: ExportWorkflowCoordinator.BatchRequest,
            export: ExportCoordinator,
            initialFormat: ExportFormat,
            initialQuality: Double,
            initialFilenamePolicy: ExportFilenamePolicy
        ) {
            self.request = request
            self.export = export
            _format = State(initialValue: initialFormat)
            _quality = State(initialValue: initialQuality)
            _appendsLook = State(initialValue: initialFilenamePolicy.appendsLook)
            _filenamePrefix = State(initialValue: initialFilenamePolicy.prefix)
            _filenameSuffix = State(initialValue: initialFilenamePolicy.suffix)
        }

        private var options: ExportOptions {
            ExportOptions(
                format: format,
                quality: quality,
                sizing: limitSize ? .longEdge(longEdge) : .fullSize,
                colorSpace: colorSpace,
                filenamePolicy: ExportFilenamePolicy(
                    appendsLook: appendsLook, prefix: filenamePrefix, suffix: filenameSuffix),
                destination: folder.map(ExportDestination.folder),
                metadata: preserveMetadata ? .preserve : .strip,
                location: preserveMetadata && includeLocation ? .include : .exclude
            )
        }

        var body: some View {
            NavigationStack {
                Group {
                    if let outcome {
                        results(outcome)
                    } else {
                        optionsForm
                    }
                }
                .navigationTitle(
                    outcome == nil ? "Export \(request.items.count) Photos" : "Batch Results"
                )
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(isRunning ? "Cancel Export" : "Close") {
                            if isRunning {
                                export.cancelBatchExport()
                            } else {
                                dismiss()
                            }
                        }
                    }
                    if outcome == nil {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(isRunning ? "Exporting…" : "Export") { startExport() }
                                .disabled(isRunning || folder == nil || request.items.isEmpty)
                        }
                    } else {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { dismiss() }
                        }
                    }
                }
            }
            .fileImporter(
                isPresented: $isFolderPickerPresented,
                allowedContentTypes: [.folder],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls): folder = urls.first
                case .failure(let error): failure = error.localizedDescription
                }
            }
            .interactiveDismissDisabled(isRunning)
        }

        private var optionsForm: some View {
            Form {
                Section("Destination") {
                    Button(folder.map { "Folder: \($0.lastPathComponent)" } ?? "Choose Folder…") {
                        isFolderPickerPresented = true
                    }
                    if let failure { Text(failure).foregroundStyle(.red) }
                }
                Section("File") {
                    Picker("Format", selection: $format) {
                        ForEach(ExportFormat.allCases) { value in Text(value.rawValue).tag(value) }
                    }
                    if format.supportsQuality {
                        VStack(alignment: .leading) {
                            LabeledContent("Quality", value: "\(Int(quality * 100))%")
                            Slider(value: $quality, in: 0.5...1, step: 0.01)
                        }
                    }
                    Picker("Color Space", selection: $colorSpace) {
                        ForEach(WorkingSpace.allCases, id: \.self) { value in
                            Text(value == .displayP3 ? "Display P3" : "sRGB").tag(value)
                        }
                    }
                }
                Section("Size") {
                    Toggle("Resize Long Edge", isOn: $limitSize)
                    if limitSize {
                        Picker("Long Edge", selection: $longEdge) {
                            ForEach([1024, 2048, 4096, 8192], id: \.self) { edge in
                                Text("\(edge) px").tag(edge)
                            }
                        }
                    }
                }
                Section("Naming") {
                    Toggle("Append Look Name", isOn: $appendsLook)
                    TextField("Prefix", text: $filenamePrefix)
                        .textInputAutocapitalization(.never)
                    TextField("Suffix", text: $filenameSuffix)
                        .textInputAutocapitalization(.never)
                }
                Section("Metadata") {
                    Toggle("Preserve Camera Metadata", isOn: $preserveMetadata)
                    Toggle("Include Location (GPS)", isOn: $includeLocation)
                        .disabled(!preserveMetadata)
                }
                if isRunning {
                    Section("Progress") {
                        ProgressView(value: export.batchProgress)
                        Text("\(export.batchCompleted) of \(export.batchTotal) complete")
                        if let current = export.batchCurrentItem { Text(current) }
                    }
                }
            }
        }

        private func results(_ outcome: ExportCoordinator.BatchOutcome) -> some View {
            List {
                Section {
                    Text(
                        outcome.cancelled
                            ? "Cancelled: \(outcome.exported) exported, \(outcome.failed) failed"
                            : "\(outcome.exported) exported, \(outcome.failed) failed")
                }
                Section("Photos") {
                    ForEach(Array(outcome.itemResults.enumerated()), id: \.offset) { _, item in
                        VStack(alignment: .leading, spacing: 3) {
                            Label(
                                item.name,
                                systemImage: item.state == .exported
                                    ? "checkmark.circle.fill" : "exclamationmark.circle")
                            if let outputName = item.outputName {
                                Text(outputName).font(.caption).foregroundStyle(.secondary)
                            } else if let reason = item.reason {
                                Text(reason).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }

        private func startExport() {
            guard let folder, !isRunning else { return }
            let capturedOptions = options
            let capturedRequest = request
            isRunning = true
            failure = nil
            Task { @MainActor in
                // The importer returns the folder without starting its security scope; the
                // coordinator starts and stops it around the job.
                let result = await export.runBatchExport(
                    capturedRequest.items,
                    document: capturedRequest.document,
                    lut: capturedRequest.lut,
                    options: capturedOptions,
                    to: folder
                )
                outcome = result
                isRunning = false
            }
        }
    }

    /// Shared, adaptive options and staged-result surface for one photo. Naming and format rules
    /// come from the same value policies used by the Mac export path.
    @MainActor
    private struct MobileSingleExportSheet: View {
        let request: ExportSingleRequest
        let prepare: (ExportOptions, String) async -> StagedSingleExport?
        let cancelStagedExport: () -> Void
        let deliverToPhotos: (StagedSingleExport) async throws -> PhotosDeliveryResult
        let finishDelivery: (StagedSingleExport, Bool, (any Error)?) -> String?
        @Environment(\.dismiss) private var dismiss
        @State private var format: ExportFormat
        @State private var quality: Double
        @State private var colorSpace: WorkingSpace = .current
        @State private var preserveMetadata = true
        @State private var includeLocation = false
        @State private var limitSize = false
        @State private var longEdge = 2048
        @State private var appendsLook: Bool
        @State private var filenamePrefix: String
        @State private var filenameSuffix: String
        @State private var isPreparing = false
        @State private var staged: StagedSingleExport?
        @State private var preparationTask: Task<Void, Never>?
        @State private var isDeliveryPresented = false
        @State private var deliveryFailure: String?
        @State private var isDeliveringToPhotos = false

        init(
            request: ExportSingleRequest,
            initialFormat: ExportFormat,
            initialQuality: Double,
            initialFilenamePolicy: ExportFilenamePolicy,
            prepare: @escaping (ExportOptions, String) async -> StagedSingleExport?,
            cancelStagedExport: @escaping () -> Void,
            deliverToPhotos: @escaping (StagedSingleExport) async throws -> PhotosDeliveryResult,
            finishDelivery: @escaping (StagedSingleExport, Bool, (any Error)?) -> String?
        ) {
            self.request = request
            self.prepare = prepare
            self.cancelStagedExport = cancelStagedExport
            self.deliverToPhotos = deliverToPhotos
            self.finishDelivery = finishDelivery
            _format = State(initialValue: initialFormat)
            _quality = State(initialValue: initialQuality)
            _appendsLook = State(initialValue: initialFilenamePolicy.appendsLook)
            _filenamePrefix = State(initialValue: initialFilenamePolicy.prefix)
            _filenameSuffix = State(initialValue: initialFilenamePolicy.suffix)
        }

        private var sourceStem: String { request.sourceStem ?? request.baseName }
        private var generatedName: String {
            filenamePolicy.baseName(source: sourceStem, look: request.lut?.name)
                + "." + format.fileExtension
        }
        private var filenamePolicy: ExportFilenamePolicy {
            ExportFilenamePolicy(
                appendsLook: appendsLook, prefix: filenamePrefix, suffix: filenameSuffix
            )
        }
        private var options: ExportOptions {
            ExportOptions(
                format: format,
                quality: quality,
                sizing: limitSize ? .longEdge(longEdge) : .fullSize,
                colorSpace: colorSpace,
                filenamePolicy: filenamePolicy,
                metadata: preserveMetadata ? .preserve : .strip,
                // Location travels inside the metadata, so stripping it excludes location too.
                location: preserveMetadata && includeLocation ? .include : .exclude
            )
        }

        var body: some View {
            NavigationStack {
                Group {
                    if let staged {
                        stagedResult(staged)
                    } else {
                        optionsForm
                    }
                }
                .navigationTitle(staged == nil ? "Export Photo" : "Export Ready")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(staged == nil ? "Cancel" : "Discard") {
                            preparationTask?.cancel()
                            cancelStagedExport()
                            dismiss()
                        }
                        .disabled(isDeliveringToPhotos)
                    }
                    if staged == nil {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(isPreparing ? "Preparing…" : "Prepare") {
                                beginPreparation()
                            }
                            .disabled(isPreparing || (limitSize && longEdge <= 0))
                        }
                    } else {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { dismiss() }
                                .disabled(isDeliveringToPhotos)
                        }
                    }
                }
            }
            // The outcome, and any retry, can only be shown while this sheet is up.
            .interactiveDismissDisabled(isDeliveringToPhotos)
            .sheet(isPresented: $isDeliveryPresented) {
                if let staged {
                    MobileExportActivitySheet(fileURL: staged.fileURL) { completed, error in
                        isDeliveryPresented = false
                        deliveryFailure = finishDelivery(staged, completed, error)
                        if completed, error == nil {
                            self.staged = nil
                            dismiss()
                        }
                    }
                    .ignoresSafeArea()
                }
            }
            .onDisappear {
                preparationTask?.cancel()
                if staged != nil { cancelStagedExport() }
            }
        }

        private var optionsForm: some View {
            Form {
                Section("File") {
                    Picker("Format", selection: $format) {
                        ForEach(ExportFormat.allCases) { value in
                            Text(value.rawValue).tag(value)
                        }
                    }
                    if format.supportsQuality {
                        VStack(alignment: .leading) {
                            LabeledContent("Quality", value: "\(Int(quality * 100))%")
                            Slider(value: $quality, in: 0.5...1, step: 0.01)
                                .accessibilityLabel("Export quality")
                        }
                    }
                    Picker("Color Space", selection: $colorSpace) {
                        ForEach(WorkingSpace.allCases, id: \.self) { value in
                            Text(value == .displayP3 ? "Display P3" : "sRGB").tag(value)
                        }
                    }
                }

                Section("Size") {
                    Toggle("Resize Long Edge", isOn: $limitSize)
                    if limitSize {
                        Picker("Long Edge", selection: $longEdge) {
                            ForEach([1024, 2048, 4096, 8192], id: \.self) { edge in
                                Text("\(edge) px").tag(edge)
                            }
                        }
                    }
                }

                Section("Naming") {
                    Toggle("Append Look Name", isOn: $appendsLook)
                    TextField("Prefix", text: $filenamePrefix)
                        .textInputAutocapitalization(.never)
                    TextField("Suffix", text: $filenameSuffix)
                        .textInputAutocapitalization(.never)
                    LabeledContent("File Name", value: generatedName)
                        .lineLimit(1)
                }

                Section("Metadata") {
                    Toggle("Preserve Camera Metadata", isOn: $preserveMetadata)
                    Toggle("Include Location (GPS)", isOn: $includeLocation)
                        .disabled(!preserveMetadata)
                }

                if isPreparing {
                    Section { ProgressView("Rendering full resolution…") }
                }
            }
        }

        private func stagedResult(_ result: StagedSingleExport) -> some View {
            Form {
                // The actions and any failure come before the details, so retry and the Files
                // alternative stay on screen in the half-height sheet.
                Section("Ready for delivery") {
                    Label(result.fileName, systemImage: "photo")
                    #if DEBUG
                        if MobileUITestLaunch.current != nil {
                            Text("Reopened image")
                                .accessibilityElement()
                                .accessibilityIdentifier("mobile-export-reopened-image")
                                .accessibilityValue(reopenedImageDescription(result))
                        }
                    #endif
                    if let deliveryFailure {
                        Label(deliveryFailure, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("mobile-single-image-delivery-failure")
                    }
                    Button(
                        isDeliveringToPhotos ? "Adding to Photos…" : "Add to Photos",
                        systemImage: "photo.badge.plus"
                    ) {
                        addToPhotos(result)
                    }
                    .disabled(isDeliveringToPhotos)
                    .accessibilityIdentifier("mobile-single-image-add-to-photos")
                    Button("Save or Share…", systemImage: "square.and.arrow.up") {
                        deliveryFailure = nil
                        isDeliveryPresented = true
                    }
                    .disabled(isDeliveringToPhotos)
                    .accessibilityIdentifier("mobile-single-image-deliver")
                }

                Section {
                    LabeledContent("Format", value: result.options.format.rawValue)
                    LabeledContent("Revision", value: String(result.revision))
                    if let lookName = result.lookName {
                        LabeledContent("Look", value: lookName)
                    }
                    if let attributes = try? FileManager.default.attributesOfItem(
                        atPath: result.fileURL.path),
                        let size = attributes[.size] as? Int64
                    {
                        LabeledContent(
                            "File Size",
                            value: ByteCountFormatter.string(fromByteCount: size, countStyle: .file)
                        )
                    }
                } footer: {
                    Text(
                        "Add the rendered file to Photos, or save it to Files and share it with another app."
                    )
                }
            }
        }

        #if DEBUG
            /// Reopen the staged file through UIKit so the app-level test checks the real encoded
            /// output without exposing the app container's temporary file URL to XCTest. The
            /// average green level shows whether the edit reached the pixels.
            private func reopenedImageDescription(_ result: StagedSingleExport) -> String {
                guard let cgImage = UIImage(contentsOfFile: result.fileURL.path)?.cgImage,
                    let space = CGColorSpace(name: CGColorSpace.sRGB)
                else { return "Unreadable" }
                var pixel = [UInt8](repeating: 0, count: 4)
                let sampled = pixel.withUnsafeMutableBytes { bytes -> Bool in
                    guard
                        let context = CGContext(
                            data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                            bytesPerRow: 4, space: space,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
                    else { return false }
                    context.draw(cgImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
                    return true
                }
                guard sampled else { return "Unreadable" }
                return [
                    "\(cgImage.width) × \(cgImage.height) pixels",
                    "green \(pixel[1])",
                    "asset \(result.assetID.map { "\($0)" } ?? "none")",
                    "revision \(result.revision)",
                ].joined(separator: ", ")
            }
        #endif

        private func beginPreparation() {
            guard !isPreparing else { return }
            isPreparing = true
            let currentOptions = options
            let currentName = generatedName
            preparationTask = Task { @MainActor in
                staged = await prepare(currentOptions, currentName)
                isPreparing = false
                preparationTask = nil
            }
        }

        private func addToPhotos(_ result: StagedSingleExport) {
            guard !isDeliveringToPhotos else { return }
            deliveryFailure = nil
            isDeliveringToPhotos = true
            Task { @MainActor in
                do {
                    // Returns only once Photos confirms the asset was added.
                    _ = try await deliverToPhotos(result)
                    staged = nil
                    dismiss()
                } catch {
                    deliveryFailure = "Photos delivery failed: \(error.localizedDescription)"
                }
                isDeliveringToPhotos = false
            }
        }
    }

    /// Presents the system's Files and sharing destinations for one already rendered file. The
    /// completion callback is the lifetime boundary: the owner keeps the source file until UIKit
    /// reports completion, cancellation, or provider failure.
    @MainActor
    private struct MobileExportActivitySheet: UIViewControllerRepresentable {
        let fileURL: URL
        let completion: @MainActor (Bool, (any Error)?) -> Void

        func makeUIViewController(context: Context) -> UIActivityViewController {
            let controller = UIActivityViewController(
                activityItems: [fileURL], applicationActivities: nil)
            controller.completionWithItemsHandler = { _, completed, _, error in
                Task { @MainActor in completion(completed, error) }
            }
            return controller
        }

        func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
    }
#endif
