#if os(iOS)
    import PhotosUI
    import SwiftUI

    /// The application scene shared by the iPhone and iPad launcher. The bundle declares a single
    /// scene, so one process has one window and one writable workspace.
    @MainActor
    public struct KromoraMobileScene: Scene {
        private let delegate: KromoraMobileAppDelegate

        public init(delegate: KromoraMobileAppDelegate) {
            self.delegate = delegate
        }

        public var body: some Scene {
            WindowGroup {
                MobileLibraryShellView(launch: delegate.launch)
                    .preferredColorScheme(.dark)
            }
            .commands { KromoraCommands() }
        }
    }

    private struct SettingsPresentation: Identifiable {
        let id = UUID()
        let path: [MobileSettingsPage]
    }

    extension View {
        /// A centered sheet at phone width on iPad; a narrow window shows it full width.
        fileprivate func phoneWidthSheet() -> some View {
            frame(idealWidth: 390, idealHeight: 844)
                .presentationSizing(.fitted)
        }
    }

    /// The two places of the mobile app: the Library and the editor. This view is layout and
    /// touch glue only: the grid, query, selection, and deletion owners are the shared ones.
    ///
    /// Opening the library is this shell's job now: mounting it calls `AppLaunch.open()`
    /// once, which builds the one composition root and starts the package open behind
    /// the window, exactly as the Mac root does. Rotating or resizing only rearranges the
    /// Library; the grid stays mounted, so its scroll anchor and selection survive.
    @MainActor
    struct MobileLibraryShellView: View {
        /// The process-wide composition root, held so the shell and the grid share one owner.
        let launch: AppLaunch
        @State private var state = LibraryShellState()
        @State private var searchText = ""
        @State private var photosSelection: [PhotosPickerItem] = []
        @State private var isChoosingFiles = false
        @State private var workspace = MobileWorkspaceModel()
        @State private var isShowingShortcuts = false
        @State private var isDropTargeted = false
        @State private var batchExportPresentation: BatchExportPresentation?
        @State private var libraries = MobileLibraryList()
        /// The settings sheet's starting path; `nil` while it is closed.
        @State private var settingsSheet: SettingsPresentation?
        @State private var isShowingWelcome = false
        @State private var welcomeChoice: MobileWelcomeChoice?
        @State private var wantsWelcomeAgain = false
        @State private var wantsFilesAfterAccessSheet = false
        #if DEBUG
            @State private var didRunUITestImport = false
        #endif

        var body: some View {
            NavigationStack {
                if let viewModel = launch.viewModel {
                    libraryDetail(viewModel: viewModel)
                        .modifier(
                            MobileKeyboardSurface(
                                viewModel: viewModel, workspace: workspace,
                                isShellCovered: isCovered(viewModel))
                        )
                        .id(ObjectIdentifier(viewModel))
                        .modifier(MenuCommandReceivers(viewModel: viewModel))
                        .photosPicker(
                            isPresented: Binding(
                                get: { viewModel.isPhotosPickerPresented },
                                set: { viewModel.isPhotosPickerPresented = $0 }
                            ),
                            selection: $photosSelection,
                            maxSelectionCount: 50,
                            matching: .images,
                            photoLibrary: .shared()
                        )
                        .onChange(of: photosSelection) { _, selection in
                            guard !selection.isEmpty else { return }
                            let selections = selection.enumerated().map {
                                PhotosImportSelection(
                                    ordinal: $0.offset,
                                    localIdentifier: $0.element.itemIdentifier
                                )
                            }
                            let provider = PhotosPickerImportProvider(items: selection)
                            Task {
                                await viewModel.photosImportReview.beginRequiringAccess(
                                    selections: selections, provider: provider
                                )
                            }
                            photosSelection = []
                        }
                        #if DEBUG
                            .task { await importUITestFixture(into: viewModel) }
                        #endif
                } else {
                    ProgressView("Opening library…")
                        .task { launch.open() }
                }
            }
            // Another library has its own composition and selection; it opens on its grid.
            .onChange(of: launch.viewModel.map(ObjectIdentifier.init)) { _, _ in
                libraries.load(from: launch.localLibraryRegistry)
            }
            .onReceive(NotificationCenter.default.publisher(for: .toggleInspector)) { _ in
                workspace.toggleInformation()
            }
            .onReceive(NotificationCenter.default.publisher(for: .showKeyboardShortcuts)) { _ in
                isShowingShortcuts = true
            }
            .onReceive(NotificationCenter.default.publisher(for: .manageLibraries)) { _ in
                settingsSheet = SettingsPresentation(path: [.libraries(exportsOnArrival: false)])
            }
            .sheet(isPresented: $isShowingShortcuts) {
                KeyboardShortcutReferenceView()
                    .presentationDetents([.medium, .large])
            }
            .sheet(
                item: $settingsSheet,
                // Creating, renaming and deleting happen in the sheet; the menu reads them after.
                onDismiss: {
                    libraries.load(from: launch.localLibraryRegistry)
                    if wantsWelcomeAgain {
                        wantsWelcomeAgain = false
                        isShowingWelcome = true
                    }
                }
            ) { presentation in
                MobileSettingsSheet(launch: launch, path: presentation.path) {
                    wantsWelcomeAgain = true
                }
                .phoneWidthSheet()
            }
            .sheet(isPresented: $isShowingWelcome, onDismiss: finishWelcome) {
                MobileWelcomeView(
                    canImport: launch.viewModel?.canImportIntoPortableLibrary == true
                ) { choice in
                    welcomeChoice = choice
                    isShowingWelcome = false
                }
                .phoneWidthSheet()
            }
            .sheet(
                isPresented: accessDeniedIsPresented,
                onDismiss: {
                    if wantsFilesAfterAccessSheet {
                        wantsFilesAfterAccessSheet = false
                        isChoosingFiles = true
                    }
                }
            ) {
                if let viewModel = launch.viewModel {
                    MobilePhotosAccessSheet(
                        onRetry: { Task { await viewModel.photosImportReview.retryDeniedRequest() } },
                        onChooseFiles: {
                            wantsFilesAfterAccessSheet = true
                            viewModel.photosImportReview.dismissAccessDenied()
                        },
                        onCancel: { viewModel.photosImportReview.dismissAccessDenied() })
                }
            }
            .sheet(item: $batchExportPresentation) { presentation in
                if let viewModel = launch.viewModel {
                    MobileBatchExportSheet(
                        request: presentation.request,
                        export: viewModel.export,
                        workflow: viewModel.exportWorkflow,
                        resume: presentation.resume
                    )
                    .presentationDetents([.medium, .large])
                }
            }
            .task {
                guard FirstRunOnboarding.shouldPresentWelcome() else { return }
                launch.open()
                await launch.waitForLibraryOpen()
                isShowingWelcome = true
            }
            .task(id: launch.viewModel.map(ObjectIdentifier.init)) {
                await offerInterruptedExport()
            }
            .fileImporter(
                isPresented: $isChoosingFiles,
                allowedContentTypes: [.image, .folder],
                allowsMultipleSelection: true
            ) { result in
                guard case .success(let urls) = result, !urls.isEmpty,
                    let viewModel = launch.viewModel
                else { return }
                // The importer hands back security-scoped URLs without starting access; the
                // import operation owns and releases each scope.
                let images = urls.filter { !$0.hasDirectoryPath }
                if !images.isEmpty {
                    let access = images.compactMap {
                        SecurityScopedResourceAccess.startAccessing($0)
                    }
                    viewModel.openImages(urls: images, access: access)
                } else if let folder = urls.first {
                    // One review sheet at a time: a second folder would supersede the first.
                    viewModel.openFolderImport(
                        folder, access: SecurityScopedResourceAccess.startAccessing(folder))
                }
            }
            .sheet(isPresented: reviewIsPresented) {
                if let viewModel = launch.viewModel {
                    PhotosImportReviewView(review: viewModel.photosImportReview)
                        .presentationDetents([.medium, .large])
                }
            }
            .sheet(isPresented: mediaIsPresented) {
                if let viewModel = launch.viewModel {
                    RemovableMediaSelectorView(
                        viewModel: viewModel, media: viewModel.libraryMediaWorkflow
                    )
                    .presentationDetents([.medium, .large])
                }
            }
        }

        /// The sheets this shell presents, during which shortcuts must not reach the photo.
        private func isCovered(_ viewModel: AppViewModel) -> Bool {
            settingsSheet != nil || isShowingWelcome || isShowingShortcuts || isChoosingFiles
                || batchExportPresentation != nil || reviewIsPresented.wrappedValue
                || accessDeniedIsPresented.wrappedValue
        }

        /// Runs what the welcome asked for. Dismissing it any other way starts empty.
        private func finishWelcome() {
            FirstRunOnboarding.markWelcomeSeen()
            let choice = welcomeChoice
            welcomeChoice = nil
            guard let viewModel = launch.viewModel else { return }
            switch choice {
            case .photos: viewModel.importFromPhotos()
            case .files: isChoosingFiles = true
            case .samples: viewModel.openImages(urls: StarterSampleLibrary.urls)
            case .empty, nil: break
            }
        }

        private var accessDeniedIsPresented: Binding<Bool> {
            Binding(
                get: { launch.viewModel?.photosImportReview.isAccessDenied ?? false },
                set: { if !$0 { launch.viewModel?.photosImportReview.dismissAccessDenied() } }
            )
        }

        /// Shows an export an earlier launch did not finish, once its library is open.
        private func offerInterruptedExport() async {
            guard let viewModel = launch.viewModel else { return }
            await launch.waitForLibraryOpen()
            guard !Task.isCancelled, launch.viewModel === viewModel,
                batchExportPresentation == nil,
                let job = viewModel.exportWorkflow.resumableExport()
            else { return }
            batchExportPresentation = BatchExportPresentation(
                request: ExportBatchRequest(items: [], document: EditDocument(), lut: nil),
                resume: job)
        }

        #if DEBUG
            /// Hands the UI test's image to the same import entry point the Files picker uses.
            private func importUITestFixture(into viewModel: AppViewModel) async {
                guard !didRunUITestImport,
                    let testLaunch = MobileUITestLaunch.current,
                    !testLaunch.importJPEGs.isEmpty
                else { return }
                didRunUITestImport = true
                await launch.waitForLibraryOpen()
                let fixtureDirectory = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ui-test-\(testLaunch.libraryID.uuidString)", isDirectory: true)
                    .appendingPathComponent("imports", isDirectory: true)
                try? FileManager.default.createDirectory(
                    at: fixtureDirectory, withIntermediateDirectories: true)
                // Numbered in argument order, so the grid's name sort is the same on every run.
                let urls = testLaunch.importJPEGs.enumerated().compactMap { index, jpeg -> URL? in
                    let url = fixtureDirectory
                        .appendingPathComponent("kromora-ui-test-import-\(index + 1).jpg")
                    guard (try? jpeg.write(to: url, options: .atomic)) != nil else { return nil }
                    return url
                }
                guard urls.count == testLaunch.importJPEGs.count else { return }
                viewModel.openImages(urls: urls)
            }
        #endif

        @ViewBuilder
        private func libraryDetail(viewModel: AppViewModel) -> some View {
            Group {
                switch workspace.stage {
                case .library:
                    MobileLibraryView(
                        viewModel: viewModel, state: state, searchText: $searchText,
                        onOpen: { workspace.open($0) },
                        onInfo: { workspace.open($0, showsInformation: true) },
                        onExportSelection: {
                            batchExportPresentation = BatchExportPresentation(
                                request: viewModel.exportTargetRequest)
                        },
                        onChooseFiles: { isChoosingFiles = true },
                        libraries: libraries,
                        onSwitchLibrary: { switchLibrary(to: $0, from: viewModel) },
                        onManageLibraries: {
                            settingsSheet = SettingsPresentation(
                                path: [.libraries(exportsOnArrival: false)])
                        },
                        onSettings: { settingsSheet = SettingsPresentation(path: []) },
                        onCoveredChange: { workspace.libraryIsCovered = $0 })
                    .task { libraries.load(from: launch.localLibraryRegistry) }
                case .edit:
                    MobileEditorView(
                        viewModel: viewModel, workspace: workspace
                    ) {
                        workspace.showLibrary()
                    }
                }
            }
            .onAppear {
                workspace.bind(viewModel)
                workspace.exportSelection = {
                    batchExportPresentation = BatchExportPresentation(
                        request: viewModel.exportTargetRequest)
                }
            }
            .modifier(MobileClipboardNotice(clipboard: viewModel.editClipboardWorkflow))
            // Images and folders, the same as Files import; anything else is refused.
            .onDrop(of: ImageDrop.providerTypes, isTargeted: $isDropTargeted) { providers in
                !isCovered(viewModel) && viewModel.handleDrop(providers: providers)
            }
            .overlay {
                if isDropTargeted {
                    Rectangle()
                        .strokeBorder(KromoraTheme.primaryAccent, lineWidth: 3)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }
            }
            .onChange(of: state.selection) { _, newSelection in
                guard let newSelection else { return }
                applyCollection(newSelection, viewModel: viewModel)
            }
            .onChange(of: viewModel.libraryPresentation.query.filter.flag) { _, flag in
                // The filter sheet's flag picker and the floating bar are two views of one filter.
                state.selection = LibraryShellState.Collection(flagFilter: flag)
            }
            .alert(
                "Something went wrong",
                isPresented: Binding(
                    get: { viewModel.status.errorMessage != nil },
                    set: { if !$0 { viewModel.status.errorMessage = nil } }
                ),
                presenting: viewModel.status.errorMessage
            ) { _ in
                Button("OK", role: .cancel) { viewModel.status.errorMessage = nil }
            } message: { message in
                Text(message)
            }
            .confirmationDialog(
                viewModel.libraryPresentation.deletionConfirmation?.title
                    ?? "Remove selected photo(s) from Library?",
                isPresented: Binding(
                    get: { viewModel.libraryPresentation.deletionConfirmation != nil },
                    set: { if !$0 { viewModel.libraryPresentation.deletionConfirmation = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let confirmation = viewModel.libraryPresentation.deletionConfirmation {
                    let actionTitle =
                        confirmation.count == 1
                        ? "Delete Photo" : "Delete \(confirmation.count) Photos"
                    Button(actionTitle, role: .destructive) {
                        viewModel.confirmDeleteSelectedLibraryItems()
                    }
                }
                Button("Cancel", role: .cancel) {
                    viewModel.libraryPresentation.deletionConfirmation = nil
                }
            } message: {
                Text(viewModel.libraryPresentation.deletionConfirmation?.message ?? "")
            }
        }

        private func switchLibrary(to instanceID: UUID, from viewModel: AppViewModel) {
            Task {
                // Pending edits that cannot be saved keep the current library open.
                let outcome = await launch.replaceLibrary(with: instanceID) { _ in .cancel }
                if outcome == .declined {
                    viewModel.status.errorMessage =
                        launch.replacementError ?? "Could not open this library."
                }
            }
        }

        private var reviewIsPresented: Binding<Bool> {
            Binding(
                get: { launch.viewModel?.photosImportReview.isPresented ?? false },
                set: { if !$0 { launch.viewModel?.photosImportReview.cancel() } }
            )
        }

        private var mediaIsPresented: Binding<Bool> {
            Binding(
                get: { launch.viewModel?.isRemovableMediaSelectorPresented ?? false },
                set: { if !$0 { launch.viewModel?.cancelRemovableMediaImport() } }
            )
        }

        /// The collections are quick flag filters over the portable query; without
        /// a bound package they set the collection's own filter, as the header does.
        private func applyCollection(
            _ collection: LibraryShellState.Collection, viewModel: AppViewModel
        ) {
            let collectionModel = viewModel.collection
            if collectionModel.isPortableWindowed {
                viewModel.setPortableFilter(
                    collection.applying(to: viewModel.libraryPresentation.query.filter))
            } else {
                collectionModel.setFilter(collection.applying(to: collectionModel.filter))
            }
        }
    }
#endif
