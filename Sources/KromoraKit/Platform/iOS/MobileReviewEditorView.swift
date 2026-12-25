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
        @State private var lastMagnification: CGFloat = 1
        @State private var isMagnifying = false
        @State private var lastPan = CGSize.zero
        @State private var viewportSize = CGSize.zero

        private var canvasState: CanvasInteractionState { viewModel.canvasState }
        private var imageExtent: CGRect {
            viewModel.previewSurface.presentationImageExtent ?? .zero
        }

        var body: some View {
            GeometryReader { geometry in
                let roomy = geometry.size.width >= 720
                VStack(spacing: 0) {
                    canvas
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    if stage == .edit {
                        editTools(roomy: roomy)
                    }
                }
                .background(KromoraTheme.canvasBackground)
                .onChange(of: geometry.size) { _, size in
                    viewportSize = size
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
                        .disabled(!canMove(by: -1))
                        Button("Next Photo", systemImage: "chevron.right") {
                            moveSelection(by: 1)
                        }
                        .disabled(!canMove(by: 1))
                        if stage == .review {
                            Button("Edit Photo", systemImage: "slider.horizontal.3") {
                                stage = .edit
                            }
                        }
                    }
                }
                .accessibilityIdentifier(
                    stage == .review ? "mobile-photo-review" : "mobile-photo-editor")
            }
        }

        private var canvas: some View {
            GeometryReader { geometry in
                let size = geometry.size
                PreviewSurfaceView(
                    surface: viewModel.previewSurface,
                    navigation: canvasState.navigation,
                    viewportSize: size,
                    onCanvasGeometryChange: { backingSize in
                        return viewModel.updateCanvasBackingSize(backingSize)
                    },
                    reduceMotion: reduceMotion
                )
                .contentShape(Rectangle())
                .simultaneousGesture(pinchGesture(in: size))
                .simultaneousGesture(panGesture(in: size))
                .simultaneousGesture(
                    SpatialTapGesture(count: 2)
                        .onEnded { value in
                            guard imageExtent.width > 0, imageExtent.height > 0 else { return }
                            viewModel.toggleCanvasZoom(at: value.location, viewportSize: size)
                        }
                )
                .simultaneousGesture(
                    DragGesture(minimumDistance: 36)
                        .onEnded { value in
                            guard stage == .review,
                                canvasState.navigation.zoom <= 1.01,
                                abs(value.translation.width) > abs(value.translation.height) * 1.35
                            else { return }
                            moveSelection(by: value.translation.width < 0 ? 1 : -1)
                        }
                )
                .onAppear {
                    viewportSize = size
                }
            }
            .navigationBarBackButtonHidden(true)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(stage == .review ? "Photo review canvas" : "Photo editing canvas")
            .accessibilityHint(
                "Pinch to zoom, double tap to fit or inspect, and swipe between photos in Review")
        }

        private func pinchGesture(in size: CGSize) -> some Gesture {
            MagnifyGesture()
                .onChanged { value in
                    guard imageExtent.width > 0, imageExtent.height > 0 else { return }
                    if !isMagnifying {
                        isMagnifying = true
                        viewModel.beginCanvasInteraction()
                    }
                    let factor = value.magnification / max(lastMagnification, 0.001)
                    lastMagnification = value.magnification
                    let anchor = CGPoint(
                        x: value.startAnchor.x * size.width,
                        y: value.startAnchor.y * size.height
                    )
                    viewModel.zoomCanvas(by: factor, at: anchor, viewportSize: size)
                }
                .onEnded { _ in
                    lastMagnification = 1
                    isMagnifying = false
                    viewModel.endCanvasInteraction()
                }
        }

        private func panGesture(in size: CGSize) -> some Gesture {
            DragGesture(minimumDistance: 4)
                .onChanged { value in
                    guard imageExtent.width > 0, imageExtent.height > 0,
                        canvasState.navigation.zoom > 1.01
                    else { return }
                    let delta = CGSize(
                        width: value.translation.width - lastPan.width,
                        height: value.translation.height - lastPan.height
                    )
                    lastPan = value.translation
                    viewModel.panCanvas(by: delta, viewportSize: size)
                }
                .onEnded { _ in lastPan = .zero }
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
                Text(viewModel.collection.selectedItem?.displayName ?? "Photo")
                    .lineLimit(1)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if roomy {
                    Text("Adjustments")
                        .font(.footnote.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.thinMaterial, in: Capsule())
                        .accessibilityLabel(
                            "Adjustment controls arrive in the next mobile editor phase")
                }
            }
            .buttonStyle(.bordered)
            .padding(.horizontal)
            .padding(.vertical, 10)
            .background(.bar)
        }

        private func canMove(by offset: Int) -> Bool {
            guard
                let index = viewModel.collection.items.firstIndex(where: {
                    $0.id == viewModel.collection.selectedItem?.id
                })
            else { return false }
            return viewModel.collection.items.indices.contains(index + offset)
        }

        private func moveSelection(by offset: Int) {
            guard let selectedID = viewModel.collection.selectedItem?.id,
                let index = viewModel.collection.items.firstIndex(where: { $0.id == selectedID }),
                viewModel.collection.items.indices.contains(index + offset)
            else { return }
            viewModel.selectCollectionImage(at: index + offset)
        }

    }
#endif
