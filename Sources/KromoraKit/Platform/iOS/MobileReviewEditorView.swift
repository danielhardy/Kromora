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
        @GestureState private var isPinchActive = false
        @GestureState private var isDragActive = false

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
            if !showsCanvas {
                return "\(photoName), \(isPreviewLoading ? "Loading" : "Unavailable")"
            }
            return "\(photoName), \(canvasState.navigation.zoomAccessibilityValue)"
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
                                editTools(roomy: roomy)
                                DevelopInspectorView(viewModel: viewModel)
                                    .frame(maxWidth: .infinity, alignment: .topLeading)
                            }
                        }
                        .frame(maxHeight: roomy ? 440 : 500)
                        .background(.regularMaterial)
                    }
                }
                .background(KromoraTheme.canvasBackground)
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
                            Button("Edit Photo", systemImage: "slider.horizontal.3") {
                                stage = .edit
                            }
                        }
                    }
                }
            }
        }

        private var canvas: some View {
            GeometryReader { geometry in
                let size = geometry.size
                PreviewSurfaceView(
                    surface: viewModel.previewSurface,
                    navigation: canvasState.navigation,
                    viewportSize: size,
                    onDrawableSizeChange: { viewModel.updatePreviewBackingSize($0) },
                    onCanvasGeometryChange: { viewModel.updateCanvasBackingSize($0) },
                    reduceMotion: reduceMotion
                )
                .overlay { loadingState }
                .contentShape(Rectangle())
                .simultaneousGesture(pinchGesture(in: size))
                .simultaneousGesture(dragGesture(in: size))
                .simultaneousGesture(
                    SpatialTapGesture(count: 2)
                        .onEnded { value in
                            guard imageExtent.width > 0, imageExtent.height > 0 else { return }
                            viewModel.toggleCanvasZoom(at: value.location, viewportSize: size)
                        }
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
                Spacer(minLength: 0)
                Text(photoName)
                    .lineLimit(1)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text("Develop")
                    .font(.footnote.weight(.medium))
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
