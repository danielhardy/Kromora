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
        }
    }

    /// The adaptive Library (P2-06): the shared Mac grid, facet sidebar, and filter
    /// controls in a `NavigationSplitView` — a collection list beside the grid on a
    /// regular width, a navigation stack on a compact one. This view is layout and
    /// touch glue only: the grid, query, selection, and deletion owners are the shared
    /// ones, and the mobile editor surface that an open hands off to arrives in P3.
    ///
    /// Opening the library is this shell's job now: mounting it calls `AppLaunch.open()`
    /// once, which builds the one composition root and starts the package open behind
    /// the window, exactly as the Mac root does. Rotating or resizing only rearranges
    /// the split; the grid stays mounted, so its scroll anchor and selection survive.
    @MainActor
    struct MobileLibraryShellView: View {
        /// The process-wide composition root, held so the shell and the grid share one owner.
        let launch: AppLaunch
        @State private var state = LibraryShellState()
        @State private var searchText = ""
        @State private var photosSelection: [PhotosPickerItem] = []
        @State private var isManagingLibraries = false
        @State private var isChoosingFiles = false
        @State private var mobileStage: MobileStage = .library
        @State private var columnVisibility: NavigationSplitViewVisibility = .automatic
        @State private var libraryColumnVisibility: NavigationSplitViewVisibility = .automatic
        @State private var batchExportPresentation: BatchExportPresentation?
        #if DEBUG
            @State private var didRunUITestImport = false
        #endif

        var body: some View {
            @Bindable var state = state
            NavigationSplitView(
                columnVisibility: $columnVisibility, preferredCompactColumn: $state.compactColumn
            ) {
                List(LibraryShellState.Collection.allCases, selection: $state.selection) {
                    collection in
                    NavigationLink(value: collection) {
                        Label(collection.title, systemImage: collection.symbol)
                    }
                    .accessibilityIdentifier("mobile-library-collection-\(collection.rawValue)")
                }
                .navigationTitle("Library")
            } detail: {
                if let viewModel = launch.viewModel {
                    libraryDetail(viewModel: viewModel)
                        .id(ObjectIdentifier(viewModel))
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
                                await viewModel.photosImportReview.beginAfterAuthorization(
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
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        isManagingLibraries = true
                    } label: {
                        Label("Manage Libraries", systemImage: "books.vertical")
                    }
                }
            }
            .onChange(of: mobileStage) { previous, current in
                if previous == .library && current != .library {
                    libraryColumnVisibility = columnVisibility
                    columnVisibility = .detailOnly
                } else if current == .library && previous != .library {
                    columnVisibility = libraryColumnVisibility
                }
            }
            // Another library has its own composition and selection; it opens on its grid.
            .onChange(of: launch.viewModel.map(ObjectIdentifier.init)) { _, _ in
                mobileStage = .library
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
            .task(id: launch.viewModel.map(ObjectIdentifier.init)) {
                await offerInterruptedExport()
            }
            .sheet(isPresented: $isManagingLibraries) {
                LocalLibraryManagerView(launch: launch)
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
            @Bindable var state = state
            Group {
                switch mobileStage {
                case .library:
                    LibraryGridView(
                        collection: viewModel.collection,
                        viewModel: viewModel,
                        onOpen: { assetID in
                            viewModel.openLibraryImageForEditing(assetID: assetID)
                            // A refused open reports its own error and stays in the Library.
                            guard viewModel.navigation.isEdit,
                                viewModel.collection.selectedItem?.id == assetID
                            else { return }
                            mobileStage = .review
                        },
                        isSelectionMode: state.isSelectionMode
                    )
                    .navigationTitle((state.selection ?? .allPhotos).title)
                    .navigationBarTitleDisplayMode(.inline)
                    .searchable(text: $searchText, prompt: "Search photos")
                    .onChange(of: searchText) { _, newText in
                        viewModel.setPortableSearch(newText)
                    }
                    .toolbar {
                        selectionModeToolbar(viewModel: viewModel)
                        sortToolbar(viewModel: viewModel)
                        ToolbarItem(placement: .primaryAction) {
                            Button {
                                viewModel.importFromPhotos()
                            } label: {
                                Label("Import from Photos", systemImage: "photo.badge.plus")
                            }
                            .disabled(!viewModel.canImportIntoPortableLibrary)
                        }
                        ToolbarItem(placement: .primaryAction) {
                            Menu {
                                Button("Choose Folder…", systemImage: "folder") {
                                    isChoosingFiles = true
                                }
                                Button("Refresh Removable Media", systemImage: "externaldrive") {
                                    viewModel.refreshRemovableMedia()
                                }
                                .disabled(!viewModel.canImportIntoPortableLibrary)
                            } label: {
                                Label("Import from Files", systemImage: "folder.badge.plus")
                            }
                            .disabled(!viewModel.canImportIntoPortableLibrary)
                        }
                    }
                case .review, .edit:
                    MobileReviewEditorView(viewModel: viewModel, stage: $mobileStage, toggleSidebar: {
                        columnVisibility = columnVisibility == .detailOnly ? .all : .detailOnly
                    }) {
                        returnToLibrary(viewModel: viewModel)
                    }
                }
            }
            // The sidebar stays usable beside Review and Edit on a regular width, so these observe
            // from the always-mounted container: choosing a collection shows its grid.
            .onChange(of: state.selection) { _, newSelection in
                guard let newSelection else { return }
                applyCollection(newSelection, viewModel: viewModel)
                if mobileStage != .library { returnToLibrary(viewModel: viewModel) }
            }
            .onChange(of: viewModel.libraryPresentation.query.filter.flag) { _, flag in
                // The header's flag picker and the sidebar are two views of one filter.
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

        private func returnToLibrary(viewModel: AppViewModel) {
            _ = viewModel.navigate(to: .grid)
            mobileStage = .library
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

        /// The sidebar collections are quick flag filters over the portable query; without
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

        @ToolbarContentBuilder
        private func selectionModeToolbar(viewModel: AppViewModel) -> some ToolbarContent {
            if state.isSelectionMode {
                ToolbarItem(placement: .primaryAction) {
                    Button("Export Selection", systemImage: "square.and.arrow.up") {
                        batchExportPresentation = BatchExportPresentation(
                            request: viewModel.selectedBatchExportRequest)
                    }
                    .disabled(viewModel.isExporting || viewModel.collection.selectedAssetIDs.isEmpty)
                    .accessibilityIdentifier("mobile-batch-export")
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", role: .destructive) {
                        if let snapshot = state.cancelSelectionMode() {
                            viewModel.restoreLibrarySelection(snapshot)
                        }
                    }
                    .accessibilityLabel("Cancel selection")
                    .accessibilityHint("Leave selection mode and restore the previous selection")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { state.endSelectionMode() }
                        .accessibilityLabel("Done selecting")
                }
            } else {
                ToolbarItem(placement: .primaryAction) {
                    Button("Select") {
                        state.beginSelectionMode(current: viewModel.collection.selection)
                    }
                    .accessibilityLabel("Select photos")
                    .accessibilityHint("Show selection controls: tap photos to add or remove them")
                }
            }
        }

        @ToolbarContentBuilder
        private func sortToolbar(viewModel: AppViewModel) -> some ToolbarContent {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    sortOption(
                        "Name", sort: .displayNameAscending, viewModel: viewModel)
                    sortOption(
                        "Newest Capture", sort: .captureDateDescending, viewModel: viewModel)
                    sortOption(
                        "Highest Rated", sort: .ratingDescending, viewModel: viewModel)
                } label: {
                    Label("Sort", systemImage: "arrow.up.arrow.down")
                }
                .accessibilityLabel("Sort order")
                .accessibilityValue(sortDescription(viewModel.libraryPresentation.query.sort))
            }
        }

        @ViewBuilder
        private func sortOption(
            _ title: String, sort: LibraryQuerySort, viewModel: AppViewModel
        ) -> some View {
            let isCurrent = viewModel.libraryPresentation.query.sort == sort
            Button {
                viewModel.setPortableSort(sort)
            } label: {
                Label(title, systemImage: isCurrent ? "checkmark" : "")
            }
            .accessibilityLabel(title)
            .accessibilityValue(isCurrent ? "Selected" : "Not selected")
        }

        private func sortDescription(_ sort: LibraryQuerySort) -> String {
            switch sort {
            case .displayNameAscending: "Name"
            case .captureDateDescending: "Newest Capture"
            case .ratingDescending: "Highest Rated"
            default: "\(sort.key.rawValue), \(sort.direction.rawValue)"
            }
        }
    }
#endif
