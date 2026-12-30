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
        let libraries: MobileLibraryList
        let onSwitchLibrary: (UUID) -> Void
        let onManageLibraries: () -> Void
        let onSettings: () -> Void
        /// Whether the filter panel is up.
        let onCoveredChange: (Bool) -> Void
        @State private var preview: LibraryPreviewModel
        @State private var isFiltering = false
        @State private var isSearching = false
        @State private var isWide = false
        @AppStorage(FirstRunOnboarding.hasDismissedHoldTipKey) private var hasDismissedHoldTip =
            false
        @FocusState private var isSearchFieldFocused: Bool

        /// The floating bar's height and margin, which the last grid row scrolls clear of.
        private static let filterBarInset: Double = 76
        private static let holdTipInset: Double = 60

        init(
            viewModel: AppViewModel, state: LibraryShellState, searchText: Binding<String>,
            onOpen: @escaping (PhotoAssetID) -> Void, onInfo: @escaping (PhotoAssetID) -> Void,
            onExportSelection: @escaping () -> Void, onChooseFiles: @escaping () -> Void,
            libraries: MobileLibraryList, onSwitchLibrary: @escaping (UUID) -> Void,
            onManageLibraries: @escaping () -> Void, onSettings: @escaping () -> Void,
            onCoveredChange: @escaping (Bool) -> Void
        ) {
            self.viewModel = viewModel
            self.state = state
            _searchText = searchText
            self.onOpen = onOpen
            self.onInfo = onInfo
            self.onExportSelection = onExportSelection
            self.onChooseFiles = onChooseFiles
            self.libraries = libraries
            self.onSwitchLibrary = onSwitchLibrary
            self.onManageLibraries = onManageLibraries
            self.onSettings = onSettings
            self.onCoveredChange = onCoveredChange
            _preview = State(
                initialValue: LibraryPreviewModel { [weak viewModel] id in
                    await viewModel?.libraryPreviewPlan(for: id)
                })
        }

        var body: some View {
            Group {
                if showsEmptyLibrary { emptyLibrary } else { browser }
            }
            .onChange(of: searchText) { _, newText in
                viewModel.setPortableSearch(newText)
            }
            .navigationBarTitleDisplayMode(.inline)
            .modifier(SelectiveCopySheetModifier(viewModel: viewModel))
            .onChange(of: isFiltering, initial: true) { _, isFiltering in
                onCoveredChange(isFiltering)
            }
        }

        /// A library with no photos at all, as opposed to one a search or filter narrows to none.
        private var showsEmptyLibrary: Bool {
            viewModel.libraryOpen.state == .ready && viewModel.collection.items.isEmpty
                && !viewModel.libraryPresentation.query.hasActiveFilters && searchText.isEmpty
                && viewModel.libraryPresentation.importProgress == nil && !state.isSelectionMode
                && viewModel.photosImportCoordinator.progress == nil
                && viewModel.photosImportCoordinator.pendingItems.isEmpty
        }

        private var emptyLibrary: some View {
            EmptyLibraryContents(
                canImport: viewModel.canImportIntoPortableLibrary,
                onPhotos: { viewModel.importFromPhotos() },
                onFiles: onChooseFiles,
                onCardOrDrive: { viewModel.refreshRemovableMedia() },
                onSamples: { viewModel.openImages(urls: StarterSampleLibrary.urls) }
            )
            .background(KromoraTheme.canvasBackground)
            .navigationTitle("")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { libraryMenu }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Settings", systemImage: "slider.horizontal.3", action: onSettings)
                }
            }
        }

        private var browser: some View {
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
            .onGeometryChange(for: Bool.self) {
                $0.size.width > $0.size.height
            } action: {
                isWide = $0
            }
            // A search keyboard must not turn a tall window into a wide one.
            .ignoresSafeArea(.keyboard)
            // Kromora's own row, not `searchable`: on iPhone the system field takes the bottom of
            // the screen, which belongs to the floating bar.
            .safeAreaBar(edge: .top, spacing: 0) {
                if showsSearchRow { searchRow }
            }
            .navigationTitle(
                state.isSelectionMode
                    ? PhotoSelectionActions.title(
                        for: viewModel.collection.selectedAssetIDs.count) : ""
            )
            .toolbar {
                if state.isSelectionMode {
                    selectionToolbar
                } else {
                    libraryToolbar
                }
            }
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
                    // The same hold menu as the photo's grid cell.
                    .contextMenu {
                        PhotoActionMenu(
                            viewModel: viewModel, photoID: item.id,
                            onExport: { onExportSelection() },
                            onEdit: { onOpen(item.id) }, onInfo: { onInfo(item.id) })
                    }
                    .accessibilityAction(named: "Edit") { onOpen(item.id) }
                    .accessibilityHint("Touch and hold for photo actions")
                PhotoRatingRow(
                    name: item.displayName, rating: item.asset.rating, flag: item.asset.flag,
                    // Selection mode rates the whole selection from its own bar.
                    showsRatingControls: window.showsRatingControls && !state.isSelectionMode,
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
                style: .compact(
                    columns: window.columns,
                    bottomInset: Self.filterBarInset + (showsHoldTip ? Self.holdTipInset : 0)),
                onInfo: onInfo,
                onExport: { _ in onExportSelection() },
                emptyMessage: LibraryEmptyMessage(query: viewModel.libraryPresentation.query),
                onEmptyMessageAction: showAllPhotos
            )
            .overlay(alignment: .bottom) { bottomBar }
        }

        private func showAllPhotos() {
            searchText = ""
            viewModel.clearPortableFilters()
            state.selection = .allPhotos
        }

        // MARK: - Floating bar

        @ViewBuilder
        private var bottomBar: some View {
            if state.isSelectionMode {
                PhotoSelectionBar(viewModel: viewModel, onExport: onExportSelection)
            } else {
                VStack(spacing: 8) {
                    if showsHoldTip { holdTip }
                    LibraryFilterBar(
                        selection: state.selection,
                        onChoose: { state.selection = $0 },
                        onSelectPhotos: {
                            state.beginSelectionMode(current: viewModel.collection.selection)
                        })
                }
            }
        }

        private var showsHoldTip: Bool {
            !hasDismissedHoldTip && !state.isSelectionMode
                && !viewModel.collection.items.isEmpty
        }

        private var holdTip: some View {
            HStack(spacing: 8) {
                Text("Hold a photo to rate, pick or reject it.")
                    .font(.subheadline.weight(.semibold))
                Spacer(minLength: 0)
                Button {
                    hasDismissedHoldTip = true
                } label: {
                    Image(systemName: "xmark")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss tip")
            }
            .foregroundStyle(Color(white: 0.08))
            .padding(.leading, 16)
            .padding(.trailing, 4)
            .frame(maxWidth: 420)
            .background(KromoraTheme.primaryAccent, in: RoundedRectangle(cornerRadius: 16))
            .padding(.horizontal, 16)
        }

        // MARK: - Toolbar

        @ToolbarContentBuilder
        private var libraryToolbar: some ToolbarContent {
            ToolbarItem(placement: .topBarLeading) { libraryMenu }
            if state.showsFullGrid {
                ToolbarItem(placement: .topBarTrailing) { showPreviewButton }
            }
            // A wide window has room for Sort beside search; narrow ones keep it in the menu.
            if isWide {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        sortPicker
                    } label: {
                        Label("Sort", systemImage: "arrow.up.arrow.down")
                    }
                    .accessibilityLabel("Sort order")
                    .accessibilityValue(sortDescription(viewModel.libraryPresentation.query.sort))
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Search", systemImage: "magnifyingglass") {
                    isSearching = true
                    isSearchFieldFocused = true
                }
            }
            ToolbarItem(placement: .topBarTrailing) { importMenu }
        }

        @ToolbarContentBuilder
        private var selectionToolbar: some ToolbarContent {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel", role: .destructive) {
                    if let snapshot = state.cancelSelectionMode() {
                        viewModel.restoreLibrarySelection(snapshot)
                    }
                }
                .accessibilityLabel("Cancel selection")
                .accessibilityHint("Leave selection mode and restore the previous selection")
            }
            if state.showsFullGrid {
                ToolbarItem(placement: .topBarTrailing) { showPreviewButton }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { state.endSelectionMode() }
                    .accessibilityLabel("Done selecting")
            }
        }

        private var showPreviewButton: some View {
            Button("Show Preview", systemImage: "rectangle.grid.1x2") {
                state.showsFullGrid = false
            }
        }

        private var libraryMenu: some View {
            Menu {
                Section {
                    ForEach(libraries.entries, id: \.instanceID) { entry in
                        let isOpen = entry.instanceID == libraries.activeID
                        Button {
                            if !isOpen { onSwitchLibrary(entry.instanceID) }
                        } label: {
                            Label(
                                MobileLibraryList.name(of: entry),
                                systemImage: isOpen ? "checkmark" : "books.vertical")
                        }
                        .accessibilityValue(isOpen ? "Open" : "")
                    }
                    Button("Manage Libraries", systemImage: "folder", action: onManageLibraries)
                }
                Menu {
                    sortPicker
                } label: {
                    Label("Sort by", systemImage: "arrow.up.arrow.down")
                    Text(sortDescription(viewModel.libraryPresentation.query.sort))
                }
                Button("Settings", systemImage: "slider.horizontal.3", action: onSettings)
            } label: {
                HStack(spacing: 4) {
                    Text(libraries.activeName)
                        .font(.headline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: 180)
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                }
                .fixedSize()
            }
            .accessibilityLabel("Library menu")
            .accessibilityIdentifier("mobile-library-menu")
        }

        private var importMenu: some View {
            Menu {
                Button("From Photos", systemImage: "photo.on.rectangle") {
                    viewModel.importFromPhotos()
                }
                Button("From Files or a Folder", systemImage: "folder", action: onChooseFiles)
                Button("From a Card or Drive", systemImage: "externaldrive") {
                    viewModel.refreshRemovableMedia()
                }
            } label: {
                Label("Import", systemImage: "plus")
            }
            .disabled(!viewModel.canImportIntoPortableLibrary)
        }

        private var sortPicker: some View {
            Picker(
                "Sort by",
                selection: Binding(
                    get: { viewModel.libraryPresentation.query.sort },
                    set: { viewModel.setPortableSort($0) }
                )
            ) {
                Text("Name").tag(LibraryQuerySort.displayNameAscending)
                Text("Newest Capture").tag(LibraryQuerySort.captureDateDescending)
                Text("Highest Rated").tag(LibraryQuerySort.ratingDescending)
            }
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

        /// Stars, camera, lens and date filters. The floating bar already shows Picks and Rejected.
        private var hasSheetFilters: Bool {
            let query = viewModel.libraryPresentation.query
            return query.filter.rating != .any || query.filter.flag == .unflagged
                || query.facets.isActive
        }

        /// Open while searching, and for as long as a search or a filter narrows the grid.
        private var showsSearchRow: Bool {
            !state.isSelectionMode
                && (isSearching || isFiltering || hasSheetFilters || !searchText.isEmpty)
        }

        private var searchRow: some View {
            VStack(spacing: 4) {
                HStack(spacing: 8) {
                    searchField
                    Button {
                        isSearchFieldFocused = false
                        isFiltering = true
                    } label: {
                        Image(
                            systemName: hasSheetFilters
                                ? "line.3.horizontal.decrease.circle.fill"
                                : "line.3.horizontal.decrease.circle"
                        )
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Filters")
                    // A popover in a wide window, a sheet in a narrow one.
                    .popover(isPresented: $isFiltering) {
                        filterPanel
                            .frame(idealWidth: 380, idealHeight: 560)
                            .presentationDetents([.medium, .large])
                    }
                    Button {
                        searchText = ""
                        isSearching = false
                    } label: {
                        Image(systemName: "xmark")
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Close search")
                }
                if hasSheetFilters {
                    HStack {
                        Text(
                            viewModel.libraryPresentation.query.activeFilterDescriptions
                                .joined(separator: ", ")
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        Spacer(minLength: 8)
                        Button("Clear", action: showAllPhotos)
                            .frame(minHeight: 44)
                            .accessibilityLabel("Clear all filters")
                    }
                }
            }
            .tint(.primary)
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
        }

        private var searchField: some View {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Search photos", text: $searchText)
                    .focused($isSearchFieldFocused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .background(.quaternary, in: Capsule())
        }

        private var filterPanel: some View {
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
        }
    }
#endif
