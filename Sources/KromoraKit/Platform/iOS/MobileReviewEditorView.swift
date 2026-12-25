#if os(iOS)
    import SwiftUI

    enum MobileStage: Equatable {
        case library
        case review
        case edit
    }

    /// Review and Edit share the one active document and preview owned by AppViewModel. The stage only
    /// changes navigation chrome; it never creates a second session or edit model.
    @MainActor
    struct MobileReviewEditorView: View {
        let viewModel: AppViewModel
        @Binding var stage: MobileStage
        let onBack: () -> Void
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var arbiter = CanvasTouchArbiter()
        @State private var isCanvasInteracting = false
        @State private var viewportSize = CGSize.zero
        @State private var isInfoPresented = false
        @State private var isReviewShowingOriginal = false
        @GestureState private var isPinchActive = false
        @GestureState private var isDragActive = false

        /// Room for the corner handles. The photo and the crop overlay take the same inset, which
        /// keeps the frame registered with the pixels it crops.
        private static let cropHandleMargin: CGFloat = 12

        private var canvasState: CanvasInteractionState { viewModel.canvasState }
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
        private var canvasAccessibilityValue: String {
            let comparison =
                isReviewShowingOriginal || viewModel.isShowingOriginal
                ? "Original, " : "Edited, "
            if !showsCanvas {
                return "\(photoName), \(isPreviewLoading ? "Loading" : "Unavailable")"
            }
            return "\(photoName), \(comparison)\(canvasState.navigation.zoomAccessibilityValue)"
        }

        var body: some View {
            GeometryReader { geometry in
                let roomy = geometry.size.width >= 720
                VStack(spacing: 0) {
                    canvas
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if stage == .edit {
                        ScrollView {
                            VStack(spacing: 0) {
                                if canvasState.isCropToolActive {
                                    cropWorkspace
                                } else {
                                    editTools(roomy: roomy)
                                    DevelopInspectorView(viewModel: viewModel)
                                        .frame(maxWidth: .infinity, alignment: .topLeading)
                                }
                            }
                        }
                        .frame(maxHeight: roomy ? 520 : 560)
                        .background(.regularMaterial)
                    }
                }
                .background(KromoraTheme.canvasBackground)
                .overlay(alignment: .bottomTrailing) {
                    if stage == .review {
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
                                toggleReviewComparison()
                            } label: {
                                Label(
                                    isReviewShowingOriginal || viewModel.isShowingOriginal
                                        ? "Show Edited" : "Show Original",
                                    systemImage: "circle.lefthalf.filled"
                                )
                            }
                            .accessibilityIdentifier("mobile-review-before-after")
                            .accessibilityHint(
                                "Shows the original photo without changing edits")
                            Button {
                                _ = viewModel.toggleSideBySide()
                            } label: {
                                Label("Side by Side", systemImage: "rectangle.split.2x1")
                            }
                            .accessibilityIdentifier("mobile-review-side-by-side")
                            Button("Edit Photo", systemImage: "slider.horizontal.3") {
                                stage = .edit
                            }
                        }
                    }
                }
                .sheet(isPresented: $isInfoPresented) {
                    ReviewInformationView(viewModel: viewModel)
                        .presentationDetents([.medium, .large])
                }
            }
        }

        private var canvas: some View {
            GeometryReader { geometry in
                let size = geometry.size
                let margin = canvasState.isCropToolActive ? Self.cropHandleMargin : 0
                Group {
                    if viewModel.isSideBySideVisible && stage == .review && size.width >= 720 {
                        HStack(spacing: 2) {
                            comparisonSurface(
                                viewModel.originalPreviewSurface, label: "Original",
                                size: size, margin: margin)
                            Rectangle().fill(.primary.opacity(0.15)).frame(width: 1)
                            comparisonSurface(
                                viewModel.previewSurface, label: "Edited",
                                size: size, margin: margin)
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
                    if canvasState.isCropToolActive, showsCanvas {
                        cropOverlay
                    } else {
                        loadingState
                    }
                }
                .contentShape(Rectangle())
                .simultaneousGesture(
                    pinchGesture(in: size), isEnabled: !canvasState.isCropToolActive
                )
                .simultaneousGesture(
                    dragGesture(in: size), isEnabled: !canvasState.isCropToolActive
                )
                .simultaneousGesture(
                    SpatialTapGesture(count: 2)
                        .onEnded { value in
                            guard !canvasState.isCropToolActive,
                                imageExtent.width > 0, imageExtent.height > 0
                            else { return }
                            viewModel.toggleCanvasZoom(at: value.location, viewportSize: size)
                        },
                    isEnabled: !canvasState.isCropToolActive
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

        private func toggleReviewComparison() {
            if viewModel.isSideBySide {
                _ = viewModel.toggleSideBySide()
                if viewModel.isComparisonAvailable {
                    _ = viewModel.showOriginal(true)
                } else {
                    isReviewShowingOriginal = true
                }
            } else if viewModel.isComparisonAvailable {
                _ = viewModel.showOriginal(!viewModel.isShowingOriginal)
                isReviewShowingOriginal = false
            } else {
                // Identity documents resolve both labels to the same source frame.
                isReviewShowingOriginal.toggle()
            }
        }

        private func comparisonSurface(
            _ surface: PreviewSurface, label: String, size: CGSize, margin: CGFloat
        ) -> some View {
            ComparisonPanel(label: label) {
                PreviewSurfaceView(
                    surface: surface,
                    navigation: canvasState.navigation,
                    viewportSize: CGSize(
                        width: max(0, size.width / 2 - 2 * margin),
                        height: max(0, size.height - 2 * margin)),
                    onDrawableSizeChange: { viewModel.updatePreviewBackingSize($0) },
                    onCanvasGeometryChange: { viewModel.updateCanvasBackingSize($0) },
                    viewSpaceRotationAngle: canvasState.cropViewSpaceRotationAngle,
                    ignoresHits: canvasState.isCropToolActive,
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

        private func pinchGesture(in size: CGSize) -> some Gesture {
            MagnifyGesture()
                .updating($isPinchActive) { _, active, _ in active = true }
                .onChanged { value in
                    let factor = arbiter.pinchChanged(magnification: value.magnification)
                    guard imageExtent.width > 0, imageExtent.height > 0 else { return }
                    beginCanvasInteraction()
                    let anchor = CGPoint(
                        x: value.startAnchor.x * size.width,
                        y: value.startAnchor.y * size.height
                    )
                    viewModel.zoomCanvas(by: factor, at: anchor, viewportSize: size)
                }
                .onEnded { _ in arbiter.pinchEnded() }
        }

        private func dragGesture(in size: CGSize) -> some Gesture {
            DragGesture(minimumDistance: 4)
                .updating($isDragActive) { _, active, _ in active = true }
                .onChanged { value in
                    let delta = arbiter.dragChanged(
                        start: value.startLocation, translation: value.translation,
                        zoom: canvasState.navigation.zoom)
                    guard let delta, imageExtent.width > 0, imageExtent.height > 0 else { return }
                    beginCanvasInteraction()
                    viewModel.panCanvas(by: delta, viewportSize: size)
                }
                .onEnded { value in
                    let step = arbiter.dragEnded(
                        translation: value.translation, zoom: canvasState.navigation.zoom,
                        swipeAllowed: stage == .review)
                    if let step { moveSelection(by: step) }
                }
        }

        @ViewBuilder
        private func editTools(roomy: Bool) -> some View {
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
                Button("Crop", systemImage: "crop.rotate") { viewModel.beginCrop() }
                    .accessibilityHint("Open crop, rotate, and straighten controls")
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
#endif
