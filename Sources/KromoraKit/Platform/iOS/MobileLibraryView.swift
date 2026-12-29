#if os(iOS)
    import SwiftUI

    /// The Library: the selected photo over the grid, or beside it in a wide window. The preview,
    /// the name row, the grid and its hold menu are shared views; this view arranges them and
    /// adds the touch navigation around them.
    @MainActor
    struct MobileLibraryView: View {
        let viewModel: AppViewModel
        @Bindable var state: LibraryShellState
        @Binding var searchText: String
        let onOpen: (PhotoAssetID) -> Void
        let onInfo: (PhotoAssetID) -> Void
        let onExportSelection: () -> Void
        let onChooseFiles: () -> Void
        let onManageLibraries: () -> Void
        @State private var preview: LibraryPreviewModel
        @State private var isFiltering = false

        /// The floating bar's height and margin, which the last grid row scrolls clear of.
        private static let filterBarInset: Double = 76

        init(
            viewModel: AppViewModel, state: LibraryShellState, searchText: Binding<String>,
            onOpen: @escaping (PhotoAssetID) -> Void, onInfo: @escaping (PhotoAssetID) -> Void,
            onExportSelection: @escaping () -> Void, onChooseFiles: @escaping () -> Void,
            onManageLibraries: @escaping () -> Void
        ) {
            self.viewModel = viewModel
            self.state = state
            _searchText = searchText
            self.onOpen = onOpen
            self.onInfo = onInfo
            self.onExportSelection = onExportSelection
            self.onChooseFiles = onChooseFiles
            self.onManageLibraries = onManageLibraries
            _preview = State(
                initialValue: LibraryPreviewModel { [weak viewModel] id in
                    await viewModel?.libraryPreviewPlan(for: id)
                })
        }

        var body: some View {
            GeometryReader { geometry in
                let window = LibraryWindowLayout(
                    size: geometry.size, showsFullGrid: state.showsFullGrid)
                let item = previewItem
                // One grid at one place in the tree, so rotating keeps its scroll position.
                let arrangement =
                    window.isSideBySide
                    ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
                arrangement {
                    if window.showsPreview, let item {
                        previewColumn(item, window: window)
                    }
                    grid(window)
                        .frame(width: item == nil ? nil : window.gridWidth)
                }
            }
            // A search keyboard must not turn a tall window into a wide one.
            .ignoresSafeArea(.keyboard)
            .navigationTitle((state.selection ?? .allPhotos).title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarTitleMenu {
                Button("Manage Libraries", systemImage: "books.vertical", action: onManageLibraries)
            }
            .searchable(text: $searchText, prompt: "Search photos")
            // A button in the top bar, so the bottom of the screen is the floating bar's.
            .searchToolbarBehavior(.minimize)
            .onChange(of: searchText) { _, newText in
                viewModel.setPortableSearch(newText)
            }
            .toolbar {
                selectionToolbar
                DefaultToolbarItem(kind: .search, placement: .topBarTrailing)
                ToolbarItemGroup(placement: .primaryAction) {
                    if state.showsFullGrid {
                        Button("Show Preview", systemImage: "rectangle.grid.1x2") {
                            state.showsFullGrid = false
                        }
                    }
                    Button("Filters", systemImage: filterSymbol) { isFiltering = true }
                    sortMenu
                    importMenu
                }
            }
            .sheet(isPresented: $isFiltering) { filterSheet }
            .modifier(SelectiveCopySheetModifier(viewModel: viewModel))
        }

        /// The active photo, or the first shown where the selection is filtered away.
        private var previewItem: ImageCollection.Item? {
            let collection = viewModel.collection
            let entries = collection.thumbnailEntries
            let activeID = collection.selection.activeID
            guard let entry = entries.first(where: { $0.id == activeID }) ?? entries.first
            else { return nil }
            return collection.resolvedItem(for: entry)?.item
        }

        @ViewBuilder
        private func previewColumn(
            _ item: ImageCollection.Item, window: LibraryWindowLayout
        ) -> some View {
            VStack(spacing: 0) {
                LibraryPhotoPreview(item: item, model: preview)
                    .frame(height: window.previewHeight)
                    // The photo may have scrolled out of the grid, which releases its thumbnail.
                    .onChange(of: item.id, initial: true) {
                        viewModel.collection.requestThumbnail(for: item.id)
                    }
                PhotoRatingRow(
                    name: item.displayName, rating: item.asset.rating, flag: item.asset.flag,
                    showsRatingControls: window.showsRatingControls,
                    onRating: { viewModel.toggleLibraryRating($0, on: item.id) },
                    onFlag: { viewModel.performLibraryContextAction(.setFlag($0), on: item.id) },
                    onInfo: { onInfo(item.id) },
                    onShowGrid: { state.showsFullGrid = true },
                    onEdit: { onOpen(item.id) })
            }
        }

        private func grid(_ window: LibraryWindowLayout) -> some View {
            LibraryGridView(
                collection: viewModel.collection,
                viewModel: viewModel,
                onOpen: onOpen,
                isSelectionMode: state.isSelectionMode,
                style: .compact(columns: window.columns, bottomInset: Self.filterBarInset),
                onInfo: onInfo
            )
            .overlay(alignment: .bottom) { filterBar }
        }

        // MARK: - Floating bar

        private var filterBar: some View {
            HStack(spacing: 8) {
                HStack(spacing: 0) {
                    ForEach(LibraryShellState.Collection.allCases) { collection in
                        let isCurrent = state.selection == collection
                        Button {
                            state.selection = collection
                        } label: {
                            Text(collection == .allPhotos ? "All" : collection.title)
                                .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                                .foregroundStyle(isCurrent ? Color(white: 0.08) : .primary)
                                .lineLimit(1)
                                // A sideways phone's grid column is narrow.
                                .fixedSize()
                                .padding(.horizontal, 12)
                                .frame(minHeight: 44)
                                .background {
                                    if isCurrent { Capsule().fill(.white.opacity(0.95)) }
                                }
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isCurrent ? .isSelected : [])
                        .accessibilityIdentifier(
                            "mobile-library-collection-\(collection.rawValue)")
                    }
                }
                .padding(4)
                .background(.regularMaterial, in: Capsule())
                if !state.isSelectionMode {
                    Button {
                        state.beginSelectionMode(current: viewModel.collection.selection)
                    } label: {
                        Text("Select")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .frame(minHeight: 52)
                            .background(.regularMaterial, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Select photos")
                    .accessibilityHint("Show selection controls: tap photos to add or remove them")
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }

        // MARK: - Toolbar

        @ToolbarContentBuilder
        private var selectionToolbar: some ToolbarContent {
            if state.isSelectionMode {
                ToolbarItem(placement: .primaryAction) {
                    Button(
                        "Export Selection", systemImage: "square.and.arrow.up",
                        action: onExportSelection
                    )
                    .disabled(
                        viewModel.isExporting || viewModel.collection.selectedAssetIDs.isEmpty
                    )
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
            }
        }

        private var importMenu: some View {
            Menu {
                Button("Import from Photos", systemImage: "photo.badge.plus") {
                    viewModel.importFromPhotos()
                }
                Button("Choose Folder…", systemImage: "folder", action: onChooseFiles)
                Button("Refresh Removable Media", systemImage: "externaldrive") {
                    viewModel.refreshRemovableMedia()
                }
            } label: {
                Label("Import", systemImage: "plus")
            }
            .disabled(!viewModel.canImportIntoPortableLibrary)
        }

        private var sortMenu: some View {
            Menu {
                sortOption("Name", sort: .displayNameAscending)
                sortOption("Newest Capture", sort: .captureDateDescending)
                sortOption("Highest Rated", sort: .ratingDescending)
            } label: {
                Label("Sort", systemImage: "arrow.up.arrow.down")
            }
            .accessibilityLabel("Sort order")
            .accessibilityValue(sortDescription(viewModel.libraryPresentation.query.sort))
        }

        private func sortOption(_ title: String, sort: LibraryQuerySort) -> some View {
            let isCurrent = viewModel.libraryPresentation.query.sort == sort
            return Button {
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

        // MARK: - Filters

        private var filterSymbol: String {
            let query = viewModel.libraryPresentation.query
            return query.filter.isFiltered || query.facets.isActive
                ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"
        }

        private var filterSheet: some View {
            NavigationStack {
                VStack(spacing: 0) {
                    ScrollView(.horizontal) {
                        LibraryFilterControls(
                            collection: viewModel.collection, viewModel: viewModel, isCompact: false
                        )
                        .padding(12)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    if viewModel.collection.isPortableWindowed {
                        LibraryFacetSidebar(viewModel: viewModel)
                    } else {
                        Spacer(minLength: 0)
                    }
                }
                .frame(maxWidth: .infinity)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { isFiltering = false }
                    }
                }
            }
            .presentationDetents([.medium, .large])
        }
    }
#endif
