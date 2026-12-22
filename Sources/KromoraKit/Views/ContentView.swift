#if os(macOS)
import AppKit
import PhotosUI
import SwiftUI

/// Main window layout: sidebar + preview + toolbar.
///
/// One of two entry points KromoraKit exposes to the executable (the other is
/// `KromoraCommands`); everything else in the module stays internal.
public struct ContentView: View {
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @State private var viewModel: AppViewModel
    @Bindable private var photosImportCoordinator: PhotosImportCoordinator
    private let inspectorState: AppViewModel.InspectorState
    @Bindable private var canvasState: CanvasInteractionState
    @Bindable private var collection: ImageCollection
    @Bindable private var exportCoordinator: ExportCoordinator
    @Bindable private var status: StatusState
    @Bindable private var chrome: ChromePresentationState
    @Bindable private var libraryPresentation: LibraryPresentationState
    @State private var photosSelection: [PhotosPickerItem] = []
    @State private var isWelcomePresented = false
    @State private var isTourPresented = false
    @State private var startTourAfterWelcome = false
    @State private var openExportAfterTour = false
    @State private var isShortcutReferencePresented = false
    @State private var keyboardRouter: KeyboardCommandRouter

    /// The window toolbar has a deliberately small crop-mode surface. Keep this as a named seam
    /// so the crop branch cannot accidentally grow the normal Edit chrome back into the workspace.
    static func toolbarMode(isCropToolActive: Bool) -> EditorToolbarMode {
        isCropToolActive ? .crop : .edit
    }

    public init() {
        let viewModel = AppViewModel(includeBundledLooks: true)
        _viewModel = State(wrappedValue: viewModel)
        _photosImportCoordinator = Bindable(wrappedValue: viewModel.photosImportCoordinator)
        inspectorState = viewModel.inspectorState
        _canvasState = Bindable(wrappedValue: viewModel.canvasState)
        _collection = Bindable(wrappedValue: viewModel.collection)
        _exportCoordinator = Bindable(wrappedValue: viewModel.export)
        _status = Bindable(wrappedValue: viewModel.status)
        _chrome = Bindable(wrappedValue: viewModel.chrome)
        _libraryPresentation = Bindable(wrappedValue: viewModel.libraryPresentation)
        _keyboardRouter = State(wrappedValue: KeyboardCommandRouter(viewModel: viewModel))
    }

    /// Allows the application delegate to share the model that owns the persistence queue, so clean
    /// termination can flush the same edit catalog the window has been using.
    public init(viewModel: AppViewModel) {
        _viewModel = State(wrappedValue: viewModel)
        _photosImportCoordinator = Bindable(wrappedValue: viewModel.photosImportCoordinator)
        inspectorState = viewModel.inspectorState
        _canvasState = Bindable(wrappedValue: viewModel.canvasState)
        _collection = Bindable(wrappedValue: viewModel.collection)
        _exportCoordinator = Bindable(wrappedValue: viewModel.export)
        _status = Bindable(wrappedValue: viewModel.status)
        _chrome = Bindable(wrappedValue: viewModel.chrome)
        _libraryPresentation = Bindable(wrappedValue: viewModel.libraryPresentation)
        _keyboardRouter = State(wrappedValue: KeyboardCommandRouter(viewModel: viewModel))
    }

    public var body: some View {
        let _ = RenderDiagnostics.noteContentViewBody()
        return
            mainContent
            .navigationTitle("")
            .tint(KromoraTheme.primaryAccent)
            .toolbarBackgroundVisibility(.visible, for: .windowToolbar)
            .toolbarBackground(KromoraTheme.toolbarChrome, for: .windowToolbar)
            .photosPicker(
                isPresented: $chrome.isPhotosPickerPresented,
                selection: $photosSelection,
                maxSelectionCount: 50,
                matching: .images,
                photoLibrary: .shared()
            )
            .onChange(of: photosSelection) { _, newSelection in
                handlePhotosSelection(newSelection)
            }
            .onChange(of: photosImportCoordinator.progress) { _, newProgress in
                if newProgress == nil {
                    photosSelection = []
                }
            }
            .modifier(FeatureSheetsModifier(viewModel: viewModel))
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.willBeginSheetNotification)) { _ in
                viewModel.cancelPendingReviewPrompt()
            }
            .onChange(of: chrome.isPhotosPickerPresented) { _, isPresented in
                if isPresented { viewModel.cancelPendingReviewPrompt() }
            }
            .onChange(of: libraryPresentation.deletionConfirmation != nil) { _, isPresented in
                if isPresented { viewModel.cancelPendingReviewPrompt() }
            }
            .sheet(
                isPresented: Binding(
                    get: { viewModel.photosImportReview.isPresented },
                    set: { if !$0 { viewModel.photosImportReview.cancel() } }
                )
            ) {
                PhotosImportReviewView(review: viewModel.photosImportReview)
            }
            .modifier(SelectiveCopySheetModifier(viewModel: viewModel))
            .sheet(
                isPresented: $isWelcomePresented,
                onDismiss: {
                    FirstRunOnboarding.markWelcomeSeen()
                    if startTourAfterWelcome {
                        startTourAfterWelcome = false
                        StarterSampleLibrary.prepareTour(viewModel: viewModel) { ready in
                            isTourPresented = ready
                        }
                    }
                }
            ) {
                WelcomeView(
                    canImportIntoLibrary: viewModel.canImportIntoPortableLibrary,
                    onImport: {
                        isWelcomePresented = false
                        Task { @MainActor in
                            await Task.yield()
                            viewModel.openImageDialog()
                        }
                    },
                    onPhotos: {
                        isWelcomePresented = false
                        Task { @MainActor in
                            await Task.yield()
                            viewModel.importFromPhotos()
                        }
                    },
                    onSamples: {
                        isWelcomePresented = false
                        StarterSampleLibrary.openForEditing(viewModel: viewModel)
                    },
                    onTour: {
                        startTourAfterWelcome = true
                        isWelcomePresented = false
                    },
                    onDismiss: { isWelcomePresented = false }
                )
            }
            .sheet(isPresented: $isTourPresented, onDismiss: {
                if openExportAfterTour {
                    openExportAfterTour = false
                    viewModel.exportDialog()
                }
            }) {
                WorkflowTourView(
                    onAction: { page in
                        switch page {
                        case .library: _ = viewModel.navigate(to: .grid)
                        case .edit: WorkflowTourView.showEdit(viewModel: viewModel)
                        case .export:
                            openExportAfterTour = true
                            isTourPresented = false
                        }
                    }, onDone: { isTourPresented = false })
            }
            .sheet(isPresented: $isShortcutReferencePresented) {
                KeyboardShortcutReferenceView()
            }
            .onReceive(NotificationCenter.default.publisher(for: .showKeyboardShortcuts)) { _ in
                isShortcutReferencePresented = true
            }
            .onAppear {
                viewModel.refreshRemovableMedia()
                if FirstRunOnboarding.shouldPresentWelcome() { isWelcomePresented = true }
            }
            .keyboardSurface(router: keyboardRouter, viewModel: viewModel)
            .modifier(MenuCommandReceivers(viewModel: viewModel))
            .alert(
                "Something went wrong",
                isPresented: Binding(
                    get: { status.errorMessage != nil },
                    set: { if !$0 { status.errorMessage = nil } }
                ),
                presenting: status.errorMessage
            ) { _ in
                Button("OK", role: .cancel) { status.errorMessage = nil }
            } message: { message in
                Text(message)
            }
            .onChange(of: status.errorMessage != nil) { _, isPresented in
                if isPresented { viewModel.cancelPendingReviewPrompt() }
            }
            .confirmationDialog(
                libraryPresentation.deletionConfirmation?.title
                    ?? "Remove selected photo(s) from Library?",
                isPresented: Binding(
                    get: { libraryPresentation.deletionConfirmation != nil },
                    set: { if !$0 { libraryPresentation.deletionConfirmation = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let confirmation = libraryPresentation.deletionConfirmation {
                    let actionTitle =
                        confirmation.count == 1
                        ? "Delete Photo" : "Delete \(confirmation.count) Photos"
                    Button(
                        actionTitle,
                        role: .destructive
                    ) {
                        viewModel.confirmDeleteSelectedLibraryItems()
                    }
                }
                Button("Cancel", role: .cancel) {
                    libraryPresentation.deletionConfirmation = nil
                }
            } message: {
                Text(libraryPresentation.deletionConfirmation?.message ?? "")
            }
    }

    private func handlePhotosSelection(_ selection: [PhotosPickerItem]) {
        guard !selection.isEmpty else { return }
        let selections = selection.enumerated().map {
            PhotosImportSelection(ordinal: $0.offset, localIdentifier: $0.element.itemIdentifier)
        }
        let provider = PhotosPickerImportProvider(items: selection)
        let review = viewModel.photosImportReview
        Task { await review.beginAfterAuthorization(selections: selections, provider: provider) }
        // The provider keeps the picked items, so the picker binding can be reset for next time.
        photosSelection = []
    }

    private func cancelPhotosImport() {
        photosImportCoordinator.cancel()
    }

    private var mainContent: some View {
        NavigationStack {
            detailContent
        }
        .background(KromoraTheme.windowBackground)
        .overlay { LibraryHandoffOverlay(handoff: viewModel.libraryHandoff) }
        .onChange(of: viewModel.navigation.mode) { old, new in
            if old == .edit, new == .grid { startReturnHandoff() }
        }
        .inspector(
            isPresented: Binding(
                get: {
                    let handoff = viewModel.libraryHandoff
                    return LibraryHandoffState.inspectorColumnIsPresented(
                        modelPresented: inspectorState.isPresented,
                        isEntering: handoff.isEntering,
                        inspectorHeldOpen: handoff.inspectorHeldOpen,
                        cropActive: canvasState.isCropToolActive
                    )
                },
                set: { isPresented in
                    let handoff = viewModel.libraryHandoff
                    guard LibraryHandoffState.acceptsInspectorColumnWrite(
                        isEntering: handoff.isEntering,
                        inspectorHeldOpen: handoff.inspectorHeldOpen,
                        cropActive: canvasState.isCropToolActive,
                        suppressWriteback: handoff.suppressInspectorWriteback
                    ) else { return }
                    inspectorState.isPresented = isPresented
                }
            )
        ) {
            InfoInspectorView(viewModel: viewModel, inspectorState: inspectorState)
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
                    if $0 > 0 { viewModel.libraryHandoff.inspectorWidth = $0 }
                }
                .inspectorColumnWidth(min: 240, ideal: 280, max: 360)
        }
    }

    /// A pointer open flies the clicked cell's photo into the editor. Reduce Motion, a missing
    /// thumbnail, or an unknown cell frame opens immediately, exactly as before.
    private func openFromLibrary(_ assetID: PhotoAssetID) {
        let handoff = viewModel.libraryHandoff
        let cell = handoff.pendingOpenFrame
        handoff.pendingOpenFrame = nil
        let image = collection.items.first { $0.id == assetID }?.thumbnail
        let flies = LibraryHandoffState.entranceFlies(
            reduceMotion: accessibilityReduceMotion, hasCell: cell != nil, hasImage: image != nil)
        // Set before the open so the workspace swap is instant and the editor mounts with its
        // chrome already held back, rather than flashing it for a frame.
        handoff.isEntering = flies
        handoff.isChromeHeld = flies
        viewModel.openLibraryImageForEditing(assetID: assetID)
        guard flies, viewModel.navigation.isEdit, let cell, let image else {
            handoff.isEntering = false
            handoff.isChromeHeld = false
            return
        }
        handoff.runEntrance(
            image: image, from: cell,
            inspectorWidth: inspectorState.isPresented ? handoff.inspectorWidth : 0)
    }

    private func startReturnHandoff() {
        guard
            LibraryHandoffState.returnFlies(
                reduceMotion: accessibilityReduceMotion,
                hasImage: collection.selectedItem?.thumbnail != nil),
            let item = collection.selectedItem, let image = item.thumbnail
        else {
            viewModel.libraryHandoff.finish()
            return
        }
        viewModel.libraryHandoff.runReturn(image: image, assetID: item.id)
    }

    /// Library stays mounted beneath the editor for the whole Edit session, so its layout, scroll
    /// offset, and cells are exactly where the user left them when a flight lands on or leaves one.
    /// The editor layer is opaque except while a flight is in the air, and the Library is inert
    /// to pointer and accessibility while the editor covers it.
    private var detailContent: some View {
        let handoff = viewModel.libraryHandoff
        let coversLibrary = viewModel.navigation.isEdit || handoff.isLeaving
        return ZStack {
            libraryLayer
                .allowsHitTesting(!coversLibrary)
                .accessibilityHidden(coversLibrary)
            KromoraTheme.canvasBackground
                .opacity(handoff.libraryScrim)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            if coversLibrary {
                editorLayer
                    .background(
                        handoff.isCanvasHeld ? KromoraTheme.canvasBackground : KromoraTheme.windowBackground
                    )
                    .opacity(handoff.isEditorHeld ? 0 : 1)
                    .transition(.opacity)
            }
        }
        .animation(
            .easeInOut(duration: 0.25).respectingReduceMotion(accessibilityReduceMotion),
            value: collection.isActive
        )
        .animation(chromeAnimation, value: canvasState.isCropToolActive)
        .animation(chromeAnimation, value: chrome.isSourceBrowserPresented)
        .animation(modeSwapAnimation, value: viewModel.navigation.mode)
        .toolbar {
            // Each cluster is its own toolbar item so the system draws one frosted group,
            // the same material as the Library/Edit picker. A fixed spacer keeps the groups
            // from merging; the flexible spacer keeps them off the inspector column.
            if Self.toolbarMode(isCropToolActive: canvasState.isCropToolActive) == .edit {
                ToolbarItem(placement: .navigation) {
                    workspaceModePicker
                }
                ToolbarSpacer(.fixed)
                ToolbarItem(placement: .navigation) {
                    cropAndAutoGroup
                }
                ToolbarSpacer(.fixed)
                ToolbarItem(placement: .navigation) {
                    canvasToolbarGroup
                }
            }
            ToolbarSpacer(.flexible)
            if Self.toolbarMode(isCropToolActive: canvasState.isCropToolActive) == .crop {
                // Cancel and Done are separate toolbar items so the system draws two capsules;
                // one shared item would tint Cancel with Done's prominent fill.
                ToolbarItem(placement: .primaryAction) {
                    cropToolbarButton(.cancel)
                }
                ToolbarSpacer(.fixed)
                ToolbarItem(placement: .primaryAction) {
                    cropToolbarButton(.done)
                }
            } else {
                ToolbarItem(placement: .primaryAction) {
                    transferToolbarPill
                }
            }
        }
    }

    private var libraryLayer: some View {
        VStack(spacing: 0) {
            LibraryGridView(
                collection: collection,
                viewModel: viewModel,
                onOpen: openFromLibrary
            )
            StatusBar(
                viewModel: viewModel, photosImportCoordinator: photosImportCoordinator,
                export: exportCoordinator, collection: collection,
                onCancelImport: cancelPhotosImport,
                onCancelExport: viewModel.cancelExport,
                onCancelAuto: viewModel.cancelAutoAdjustment)
        }
    }

    private var editorLayer: some View {
        HStack(spacing: 0) {
            if !canvasState.isCropToolActive,
                chrome.isSourceBrowserPresented && !collection.items.isEmpty
            {
                // This is a transient image browser beside the active editor, sharing
                // selection with the filmstrip; it is not a navigation hierarchy for the
                // Grid/Edit workspaces. Keep its independent toggle and crop-mode behavior.
                // The window toolbar's native safe area docks it below the bar.
                HStack(spacing: 0) {
                    SourceBrowserView(viewModel: viewModel)
                        .frame(width: 240)
                    Divider()
                }
                .transition(sourceBrowserTransition)
            }

            VStack(spacing: 0) {
                EditorCanvasLayout(
                    isChromeHidden: canvasState.isCropToolActive
                        || viewModel.libraryHandoff.isChromeHeld
                                || viewModel.libraryHandoff.isRetractingChrome,
                    reservesChromeSpace: !canvasState.isCropToolActive
                        && (viewModel.libraryHandoff.isChromeHeld
                            || viewModel.libraryHandoff.isRetractingChrome),
                    reduceMotion: accessibilityReduceMotion
                ) { surfaceSize in
                    PreviewView(viewModel: viewModel, surfaceHeight: surfaceSize.height)
                        .opacity(viewModel.libraryHandoff.isCanvasHeld ? 0 : 1)
                        .onGeometryChange(for: CGRect.self) {
                            $0.frame(in: .global)
                        } action: {
                            viewModel.libraryHandoff.updateCanvasFrame($0)
                        }
                } chrome: {
                    if collection.isActive {
                        VStack(spacing: 0) {
                            CullingBarView(
                                viewModel: viewModel,
                                collection: collection,
                                isCompact: true,
                                surface: KromoraTheme.canvasBackground
                            )
                            FilmstripView(
                                collection: collection,
                                settings: viewModel.settings,
                                viewModel: viewModel
                            ) { index, modifiers in
                                viewModel.selectCollectionImage(
                                    at: index, modifiers: modifiers)
                            }
                        }
                    }
                }

                StatusBar(
                    viewModel: viewModel,
                    photosImportCoordinator: photosImportCoordinator,
                    export: exportCoordinator,
                    collection: collection,
                    showsKeyHints: false,
                    surface: KromoraTheme.canvasBackground,
                    onCancelImport: cancelPhotosImport,
                    onCancelExport: viewModel.cancelExport,
                    onCancelAuto: viewModel.cancelAutoAdjustment
                )
            }
        }
    }

    /// Returning to Library with a flight swaps instantly: a cross-fade would reflow the grid
    /// (columns re-pack while the inspector leaves) under the contracting photo. Entering keeps the
    /// quick cross-fade so the grid fades out behind the growing photo; so do changes with no flight,
    /// such as the toolbar picker.
    private var modeSwapAnimation: Animation? {
        let returnsWithFlight =
            viewModel.navigation.isGrid
            && LibraryHandoffState.returnFlies(
                reduceMotion: accessibilityReduceMotion,
                hasImage: collection.selectedItem?.thumbnail != nil)
        guard !returnsWithFlight else { return nil }
        return .easeInOut(duration: 0.2).respectingReduceMotion(accessibilityReduceMotion)
    }

    private var chromeAnimation: Animation? {
        .easeInOut(duration: 0.3).respectingReduceMotion(accessibilityReduceMotion)
    }

    private var sourceBrowserTransition: AnyTransition {
        accessibilityReduceMotion
            ? .opacity
            : .move(edge: .leading).combined(with: .opacity)
    }

    private var workspaceModePicker: some View {
        Picker(
            "Workspace",
            selection: Binding(
                get: { viewModel.navigation.mode },
                set: { viewModel.navigate(to: $0) }
            )
        ) {
            ForEach(NavigationState.Mode.allCases) { mode in
                Text(mode.title)
                    .tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 142)
        .focusable(false)
        .help("Library (G) or Edit (E)")
    }

    /// [Crop, Auto]. A navigation control group is the same kind of system control as the
    /// Library/Edit picker, so it picks up the toolbar frost instead of a painted capsule.
    private var cropAndAutoGroup: some View {
        ControlGroup {
            Button {
                viewModel.toggleCropTool()
            } label: {
                Label("Crop", systemImage: "crop")
            }
            .help("Crop the photo with a freeform or preset frame")
            .disabled(!viewModel.toolbarPhotoActionsAvailable)

            AutoToolbarButton(isInProgress: viewModel.isAutoAdjustmentInProgress) {
                viewModel.runAutoAdjustment()
            }
            .accessibilityLabel("Auto photo adjustment")
            .accessibilityHint(
                "Analyze the source and replace global Light and Color controls; other edits remain unchanged"
            )
            .help(viewModel.autoAdjustmentHelp)
            .disabled(
                !viewModel.toolbarPhotoActionsAvailable
                    || (!viewModel.canRunAutoAdjustment && !viewModel.isToolbarPhotoTransitioning)
                    || viewModel.isAutoAdjustmentInProgress
            )
        }
        .controlGroupStyle(.navigation)
        .labelStyle(.iconOnly)
        .tint(nil)
        .fixedSize()
    }

    /// [Zoom, Side by Side, Reset].
    private var canvasToolbarGroup: some View {
        ControlGroup {
            CanvasToolbarControls(
                viewModel: viewModel,
                canvasState: viewModel.canvasState,
                hasImage: viewModel.toolbarPhotoActionsAvailable
            )

            Button {
                viewModel.toggleSideBySide()
            } label: {
                Label(
                    viewModel.isSideBySide ? "Single View" : "Side by Side",
                    systemImage: viewModel.isSideBySide ? "rectangle" : "rectangle.split.2x1"
                )
            }
            .accessibilityLabel("Comparison view")
            .accessibilityValue(viewModel.isSideBySide ? "Side by side" : "Single photo")
            .accessibilityHint("Switch comparison view (V)")
            .help(
                "Switch between single-photo and side-by-side comparison (V). Hold ⌘\\ or Space to show original in single view."
            )
            .tint(viewModel.isSideBySide ? KromoraTheme.primaryAccent : nil)
            .disabled(!viewModel.toolbarPhotoActionsAvailable)

            resetToolbarButton
        }
        .controlGroupStyle(.navigation)
        .labelStyle(.iconOnly)
        .fixedSize()
    }

    private var resetToolbarButton: some View {
        Menu {
            Button(
                canvasState.isCropToolActive ? "Reset Crop" : "Reset " + inspectorState.tab.title
            ) {
                if canvasState.isCropToolActive {
                    viewModel.resetCrop()
                } else {
                    viewModel.resetInspectorSection()
                }
            }
            .disabled(!canvasState.isCropToolActive && inspectorState.tab == .info)
            Divider()
            Button("Reset Photo") {
                viewModel.resetPhoto()
            }
        } label: {
            Label("Reset", systemImage: "arrow.counterclockwise")
        }
        .menuIndicator(.hidden)
        .neutralMenu()
        .help("Reset the current adjustment section or the whole photo")
        .disabled(!viewModel.toolbarPhotoActionsAvailable)
    }

    private var transferToolbarPill: some View {
        ControlGroup {
            Menu {
                Button("Open Image…") {
                    viewModel.openImageDialog()
                }
                .disabled(!viewModel.canImportIntoPortableLibrary)
                Divider()
                Button("Import from Photos…") {
                    viewModel.importFromPhotos()
                }
                .disabled(!viewModel.canImportIntoPortableLibrary)
                Button("Import Folder…") {
                    viewModel.chooseSourceFolder()
                }
                .disabled(!viewModel.canImportIntoPortableLibrary)
                RemovableMediaMenu(viewModel: viewModel, media: viewModel.libraryMediaWorkflow)
                if !collection.items.isEmpty {
                    Button("Rebuild Library Index") {
                        viewModel.refreshSource()
                    }
                }
                if photosImportCoordinator.progress != nil {
                    Divider()
                    Button("Cancel Photos Import") {
                        cancelPhotosImport()
                    }
                }
            } label: {
                Label("Import", systemImage: "photo.on.rectangle")
            }
            .menuIndicator(.hidden)
            .help("Import images from a file, Photos, folder, or removable media")

            Button {
                viewModel.shareDialog()
            } label: {
                Label("Export", systemImage: "square.and.arrow.up")
            }
            .background {
                if let delivery = viewModel.appKitExportDelivery {
                    ShareAnchorView(delivery: delivery)
                }
            }
            .disabled(!viewModel.toolbarPhotoActionsAvailable)
            // ⌘S remains bound only to the File ▸ Export menu item.
            .help("Export selected photos or the active photo (⌘S)")
        }
        .controlGroupStyle(.navigation)
        .labelStyle(.iconOnly)
        // Import and Export are peers with no single primary action, so the pill stays neutral
        // instead of inheriting the window-wide accent.
        .tint(nil)
        .fixedSize()
    }

    private func cropToolbarButton(_ role: CropToolbarControls.Role) -> some View {
        CropToolbarControls(
            role: role,
            viewModel: viewModel,
            hasImage: viewModel.toolbarPhotoActionsAvailable
        )
        .labelStyle(.iconOnly)
        .transition(.opacity)
        .animation(chromeAnimation, value: canvasState.isCropToolActive)
    }
}

enum EditorToolbarMode: Equatable {
    case edit
    case crop
}

/// The Auto action changes its symbol while its work is running. Both symbols share one toolbar
/// icon box, so the button footprint stays put. The hidden presentation is removed from
/// accessibility because the button supplies the stable action label and hint above.
struct AutoToolbarButton: View {
    let isInProgress: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            // One symbol. Stacking both let the toolbar control group keep the hourglass,
            // which is only shown while Auto is running.
            Image(systemName: isInProgress ? "hourglass" : "wand.and.stars")
                .frame(width: 18, height: 16)
                .accessibilityHidden(true)
        }
    }
}

/// Toolbar controls backed by the narrow canvas publisher. A zoom or crop-handle update can
/// refresh this small control group without causing `ContentView`'s broad model observation to
/// participate in the interaction.
private struct CanvasToolbarControls: View {
    let viewModel: AppViewModel
    @Bindable var canvasState: CanvasInteractionState
    let hasImage: Bool

    var body: some View {
        // Canvas navigation is presentation-only; these controls never touch the edit document.
        Menu {
            Button("Fit") { viewModel.fitCanvas() }
            Button("Fill") { viewModel.fillCanvas() }
            Divider()
            ForEach([0.25, 0.5, 1.0, 2.0, 4.0, 8.0], id: \.self) { zoom in
                Button("\(Int(zoom * 100))% of Fit") {
                    viewModel.setCanvasZoom(CGFloat(zoom))
                }
            }
            Divider()
            Button("Reset View") { viewModel.resetCanvas() }
        } label: {
            // Icon-only. A title next to the symbol reserved the percent string's width and left a blank slot.
            Label("Zoom", systemImage: "magnifyingglass")
        }
        .menuIndicator(.hidden)
        .neutralMenu()
        .help(
            "Canvas zoom \(canvasState.navigation.zoomAccessibilityValue). "
                + "Zoom out stops at Fit or 100% source scale."
        )
        .accessibilityLabel("Canvas zoom")
        .accessibilityValue(canvasState.navigation.zoomAccessibilityValue)
        .disabled(!hasImage)
    }
}

/// The only sidebar toggle. It lives in the inspector toolbar: beside import and export
/// while that column is closed, and at the column's trailing edge while it is open.
struct EditorSidebarToolbarButton: View {
    let isPresented: Bool
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Info", systemImage: "sidebar.right")
        }
        .labelStyle(.iconOnly)
        .accessibilityLabel("Editor sidebar")
        .accessibilityValue(isPresented ? "Shown" : "Hidden")
        .accessibilityHint("Show or hide the editor sidebar")
        .help(isPresented ? "Hide the editor sidebar" : "Show the editor sidebar")
        .disabled(!isEnabled)
    }
}

/// Crop owns the window toolbar while its draft is open: Cancel, then Done, in separate toolbar
/// items. Done is the only
/// control that keeps the window accent; Cancel resets the inherited tint. Undo stays available
/// through Edit > Undo and Cmd-Z, which re-seed the draft from the restored history state.
private struct CropToolbarControls: View {
    enum Role {
        case cancel
        case done
    }

    let role: Role
    let viewModel: AppViewModel
    let hasImage: Bool

    var body: some View {
        switch role {
        case .cancel: cancelButton
        case .done: doneButton
        }
    }

    private var cancelButton: some View {
        Button {
            viewModel.cancelCrop()
        } label: {
            Label("Cancel", systemImage: "xmark")
        }
        .accessibilityLabel("Cancel")
        .help("Cancel the current crop (Escape)")
        .buttonStyle(.glass)
        .tint(nil)
        .disabled(!hasImage)
    }

    private var doneButton: some View {
        Button {
            viewModel.commitCrop()
        } label: {
            Label("Done", systemImage: "checkmark")
        }
        .buttonStyle(.glassProminent)
        .accessibilityLabel("Done")
        .help("Apply the crop and return to Edit (Return)")
        .disabled(!hasImage)
    }
}

// The File menu, its notification names, and `MenuCommandReceivers` live in
// MenuCommands.swift.

/// Draws the handoff photo above the whole window. It never takes hits or accessibility focus.
private struct LibraryHandoffOverlay: View {
    let handoff: LibraryHandoffState

    var body: some View {
        GeometryReader { proxy in
            if let flight = handoff.flight {
                let origin = proxy.frame(in: .global).origin
                Image(decorative: flight.image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: flight.frame.width, height: flight.frame.height)
                    .clipShape(RoundedRectangle(cornerRadius: flight.cornerRadius))
                    .opacity(flight.opacity)
                    .position(x: flight.frame.midX - origin.x, y: flight.frame.midY - origin.y)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
#endif
