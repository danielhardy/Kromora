import SwiftUI

#if os(macOS)
    import AppKit
#endif

/// The grid-first browsing surface for a source collection.
///
/// `LazyVStack` is important here: the collection may contain thousands of `PhotoAsset` values, but
/// SwiftUI only hosts the rows around the viewport. Row models are cheap (an id and an index range)
/// and every row is declared, so the scroll position never changes the view structure. Hosted cells still request a fast preview from
/// `onAppear`, and release in-flight work from `onDisappear`. That callback is not the admission
/// signal for the first screen — SwiftUI can leave visible cells unannounced until a click — so
/// the grid also admits every photo in the visible grid, originals first and edited renders
/// immediately after.
struct LibraryGridView: View {
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Bindable var collection: ImageCollection
    let viewModel: AppViewModel
    let onOpen: (PhotoAssetID) -> Void
    /// Touch selection mode (iOS): taps toggle photos into the selection instead of
    /// replacing it. The Mac grid never sets this — its Command/Shift clicks carry the
    /// modifiers directly — so the flag defaults off and Mac interaction is unchanged.
    var isSelectionMode = false
    /// Cell size, caption space and chrome. The default is the Mac grid.
    var style = LibraryGridStyle.standard
    /// Touch only: the hold menu's Info action.
    var onInfo: (PhotoAssetID) -> Void = { _ in }
    /// Touch only: the hold menu's Export action, offered where the host can export.
    var onExport: ((PhotoAssetID) -> Void)?
    /// Replaces the empty state where the host knows why nothing is shown.
    var emptyMessage: LibraryEmptyMessage?
    var onEmptyMessageAction: () -> Void = {}
    /// Only the touch grid records taps here.
    @State private var doubleTap = LibraryDoubleTap()

    private var layout: LibraryGridLayout { style.layout }
    private var contentPadding: Double { style.contentPadding }
    @SceneStorage("libraryFacetSidebarPresented") private var isFacetSidebarPresented = false
    /// Scroll anchor: the stable ID of the first photo in the topmost visible row. Only
    /// changes when the viewport crosses a row boundary, so scrolling inside a row never
    /// re-runs this body. Anchoring by ID (persisted in scene storage) rather than by row
    /// number means rotation, a window resize, or remounting the grid restores the same
    /// photo to the top of the viewport at the new column count.
    @State private var anchoredAssetID: PhotoAssetID?
    /// The anchor's scene-storage mirror: the reactive `@State` above drives the body,
    /// this persists the same ID across scene restoration (rotation rebuilds, relaunch).
    @SceneStorage("libraryGridAnchorAssetID") private var persistedAnchorAssetIDRaw = ""
    /// True until the persisted photo has been scrolled into place, or shown to be stale.
    /// Geometry callbacks at offset 0 would otherwise replace the saved ID before restore.
    @State private var hasCompletedAnchorRestore = false
    @State private var admittedThumbnailIDs: [PhotoAssetID] = []

    var body: some View {
        let _ = RenderDiagnostics.noteGridBody()
        let entries = collection.thumbnailEntries
        let pending = viewModel.photosImportCoordinator.pendingItems
        let isBlank = entries.isEmpty && pending.isEmpty
        let activeAnchor = LibraryGridScrollAnchor.resolvedID(
            current: anchoredAssetID, persistedRaw: persistedAnchorAssetIDRaw)

        return VStack(spacing: 0) {
            if style.showsHeader {
                header
            }
            LibraryImportProgressBar(viewModel: viewModel)
            HStack(spacing: 0) {
                GeometryReader { geometry in
                    if isBlank, let emptyMessage {
                        LibraryEmptyMessageView(message: emptyMessage, action: onEmptyMessageAction)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if isBlank {
                        LibraryEmptyState(collection: collection, viewModel: viewModel)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        let contentWidth = max(1, geometry.size.width - contentPadding * 2)
                        let metrics = layout.metrics(for: contentWidth)
                        let pitch = layout.rowHeight(for: metrics) + layout.spacing
                        let rowCount = layout.rowCount(
                            itemCount: entries.count, columns: metrics.columns)
                        let window = 0..<rowCount
                        let rows = LibraryGridRowModel.rows(
                            in: window, itemCount: entries.count, columns: metrics.columns,
                            entries: entries)
                        let rowHeight = CGFloat(layout.rowHeight(for: metrics))
                        let spacing = CGFloat(layout.spacing)
                        let pendingRows = stride(from: 0, to: pending.count, by: metrics.columns)
                            .map { start in
                                Array(pending[start..<min(pending.count, start + metrics.columns)])
                            }
                        let pendingHeight = Double(pendingRows.count) * pitch
                        let visibleIDs = visibleThumbnailIDs(
                            entries: entries,
                            width: contentWidth,
                            viewportHeight: geometry.size.height,
                            pitch: pitch,
                            columns: metrics.columns,
                            anchoredAssetID: activeAnchor
                        )
                        ScrollViewReader { proxy in
                            ScrollView {
                                // Every row is declared; LazyVStack realizes only those near the viewport.
                                // Swapping rows for gap spacers as the scroll position changed made the
                                // pane's hosting view re-invalidate its constraints until AppKit aborted
                                // (see the Library grid note in docs/architecture/engineering.md).
                                LazyVStack(alignment: .leading, spacing: spacing) {
                                    ForEach(pendingRows, id: \.first?.ordinal) { row in
                                        HStack(alignment: .top, spacing: spacing) {
                                            ForEach(row) { item in
                                                LibraryImportSkeletonCell(
                                                    name: item.name, edge: metrics.cellEdge,
                                                    style: style.cellStyle)
                                            }
                                        }
                                        .frame(
                                            maxWidth: .infinity, minHeight: rowHeight,
                                            maxHeight: rowHeight, alignment: .topLeading)
                                    }
                                    ForEach(rows) { row in
                                        LibraryGridRow(
                                            indices: row.indices,
                                            entries: entries,
                                            collection: collection,
                                            settings: viewModel.settings,
                                            cellEdge: metrics.cellEdge,
                                            rowHeight: rowHeight,
                                            spacing: layout.spacing,
                                            admittedThumbnailIDs: admittedThumbnailIDs,
                                            onSelect: select(id:flags:),
                                            onOpen: onOpen,
                                            isSelectionMode: isSelectionMode,
                                            cellStyle: style.cellStyle,
                                            onInfo: onInfo,
                                            onExport: onExport,
                                            onTouchTap: touchTap(id:held:),
                                            viewModel: viewModel,
                                            onAppearIndex: {
                                                viewModel.loadMorePortableIfNeeded(currentIndex: $0)
                                            }
                                        )
                                    }
                                }
                                .padding(CGFloat(contentPadding))
                                .padding(.bottom, CGFloat(style.bottomInset))
                                .frame(
                                    maxWidth: .infinity,
                                    minHeight: geometry.size.height,
                                    alignment: .top
                                )
                                .onAppear {
                                    collection.libraryGridColumns = metrics.columns
                                    admitVisibleThumbnails(visibleIDs)
                                }
                                .onChange(of: metrics.columns) { _, columns in
                                    collection.libraryGridColumns = columns
                                }
                                .onChange(of: visibleIDs) { _, ids in
                                    admitVisibleThumbnails(ids)
                                }
                            }
                            .onScrollGeometryChange(for: PhotoAssetID?.self) { scroll in
                                // Reduce the continuous offset to a row index so the action fires only
                                // when the viewport crosses a row boundary, then anchor by the stable
                                // ID of that row's first photo. The ID survives column-count changes
                                // that a row number would not.
                                let top = max(
                                    0,
                                    scroll.contentOffset.y + scroll.contentInsets.top
                                        - contentPadding - pendingHeight)
                                let row = Int(top / pitch)
                                let index = min(entries.count - 1, max(0, row * metrics.columns))
                                return entries.isEmpty ? nil : entries[index].id
                            } action: { _, id in
                                // A remount starts at offset 0. Ignore that first geometry until the
                                // persisted photo has been restored, or the saved ID would be lost.
                                guard hasCompletedAnchorRestore || persistedAnchorAssetIDRaw.isEmpty
                                else { return }
                                anchoredAssetID = id
                                if let id { persistedAnchorAssetIDRaw = id.raw }
                            }
                            // The ScrollView exists only once entries do, so one restore per
                            // appearance is enough. Reconciling on every entries change would
                            // snap the viewport to a row boundary as pages and imports arrive.
                            .onAppear {
                                restorePersistedAnchor(
                                    entries: entries, columns: metrics.columns, proxy: proxy)
                            }
                            // Skeletons alone can mount the ScrollView before any photo exists.
                            .onChange(of: entries.isEmpty) { _, isEmpty in
                                guard !isEmpty, !hasCompletedAnchorRestore else { return }
                                restorePersistedAnchor(
                                    entries: entries, columns: metrics.columns, proxy: proxy)
                            }
                            .onChange(of: metrics.columns) { _, columns in
                                // A resize re-packs the rows; scroll the anchored photo's row back to
                                // the top so the viewport follows the photo, not the offset.
                                restoreScrollPosition(
                                    activeAnchor, entries: entries, columns: columns, proxy: proxy)
                            }
                        }
                        .accessibilityLabel(
                            "\(collection.portableTotalCount ?? collection.items.count) photos"
                        )
                        .background(KromoraTheme.windowBackground)
                    }
                }
                #if os(macOS)
                    if isFacetSidebarPresented, collection.isPortableWindowed {
                        HStack(spacing: 0) {
                            Divider()
                            LibraryFacetSidebar(viewModel: viewModel)
                        }
                        .transition(accessibilityReduceMotion ? .opacity : .move(edge: .trailing))
                    }
                #endif
            }
            .clipped()
            .animation(
                accessibilityReduceMotion ? nil : .smooth(duration: 0.25),
                value: isFacetSidebarPresented
            )
        }
        .background(KromoraTheme.windowBackground)
        #if os(iOS)
            // A trailing column would squeeze the grid to nothing at a compact width, so
            // iOS presents the same sidebar as a sheet; the Mac column above is unchanged.
            .sheet(isPresented: $isFacetSidebarPresented) {
                if collection.isPortableWindowed {
                    LibraryFacetSidebar(viewModel: viewModel)
                }
            }
        #endif
        .onAppear {
            RenderDiagnostics.noteGridMount()
            if anchoredAssetID == nil, !persistedAnchorAssetIDRaw.isEmpty {
                anchoredAssetID = PhotoAssetID(rawValue: persistedAnchorAssetIDRaw)
            }
            collection.beginThumbnailDemand()
        }
        .onDisappear { RenderDiagnostics.noteGridUnmount() }
        .overlay(alignment: .bottomLeading) {
            if collection.isScanning {
                Label("Scanning…", systemImage: "arrow.triangle.2.circlepath")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                    .padding(12)
            }
        }
    }

    @ViewBuilder
    private var header: some View {
        HStack(spacing: 0) {
            CullingBarView(viewModel: viewModel, collection: collection)
            Divider()
                .frame(height: 28)
            if collection.isPortableWindowed {
                LibraryFacetToolbarControls(
                    viewModel: viewModel, isSidebarPresented: $isFacetSidebarPresented)
                Divider()
                    .frame(height: 28)
            }
            Button(role: .destructive) {
                viewModel.requestDeleteSelectedLibraryItems()
            } label: {
                Label("Delete", systemImage: "trash")
            }
            .neutralActionButton()
            .help("Remove the selected photo(s) from the Library (Delete)")
            #if os(macOS)
                .accessibilityHint(
                    "Move managed originals to the macOS Trash; keep referenced originals"
                )
            #else
                .accessibilityHint(
                    "Move managed originals to Recently Deleted; keep referenced originals"
                )
            #endif
            // `deletionCandidates` copies asset names for the confirmation sheet. The
            // button only needs to know whether a selection exists.
            .disabled(
                collection.selection.selectedIDs.isEmpty && collection.selection.activeID == nil
            )
            .padding(.horizontal, 12)
        }
        .background(KromoraTheme.secondaryChrome)
        Divider()
    }

    private func restorePersistedAnchor(
        entries: [ImageCollection.ThumbnailEntry],
        columns: Int,
        proxy: ScrollViewProxy
    ) {
        let anchor = LibraryGridScrollAnchor.resolvedID(
            current: anchoredAssetID, persistedRaw: persistedAnchorAssetIDRaw)
        guard let anchor else {
            hasCompletedAnchorRestore = true
            return
        }
        if let rowID = LibraryGridScrollAnchor.rowID(
            for: anchor, entries: entries, columns: columns, layout: layout)
        {
            anchoredAssetID = anchor
            // A new ScrollView already shows the first row; scrolling to it would clip the
            // padding above it.
            if rowID.firstAsset != entries.first?.id {
                proxy.scrollTo(rowID, anchor: .top)
            }
            hasCompletedAnchorRestore = true
            return
        }
        // An empty collection may still be loading, so it never discards the saved ID.
        guard LibraryGridScrollAnchor.shouldClearMissingAnchor(anchor, entryIDs: entries.map(\.id))
        else { return }
        anchoredAssetID = nil
        persistedAnchorAssetIDRaw = ""
        hasCompletedAnchorRestore = true
    }

    private func restoreScrollPosition(
        _ id: PhotoAssetID?,
        entries: [ImageCollection.ThumbnailEntry],
        columns: Int,
        proxy: ScrollViewProxy
    ) {
        guard let id,
            let rowID = LibraryGridScrollAnchor.rowID(
                for: id, entries: entries, columns: columns, layout: layout)
        else { return }
        proxy.scrollTo(rowID, anchor: .top)
    }

    private func visibleThumbnailIDs(
        entries: [ImageCollection.ThumbnailEntry],
        width: Double,
        viewportHeight: Double,
        pitch: Double,
        columns: Int,
        anchoredAssetID: PhotoAssetID?
    ) -> [PhotoAssetID] {
        // Resolve the anchored photo to its row at the current column count, so the
        // admitted window follows the anchor across a resize instead of a row number.
        let anchorRow =
            anchoredAssetID
            .flatMap { id in entries.firstIndex(where: { $0.id == id }) }
            .map { layout.row(containingItemIndex: $0, columns: columns) } ?? 0
        return layout.visibleIndices(
            itemCount: entries.count,
            width: width,
            viewportHeight: viewportHeight,
            // Half a row past the boundary keeps the floor() in the layout stable.
            scrollOffset: contentPadding + (Double(anchorRow) + 0.5) * pitch,
            contentOrigin: contentPadding
        ).map { entries[$0].id }
    }

    private func admitVisibleThumbnails(_ ids: [PhotoAssetID]) {
        let previous = Set(admittedThumbnailIDs)
        let next = Set(ids)
        admittedThumbnailIDs = ids
        collection.beginThumbnailDemand()
        collection.requestVisibleThumbnails(for: ids)
        for id in previous.subtracting(next) {
            collection.releaseThumbnail(for: id)
        }
    }

    /// Selects at once, and opens when this tap completes a double tap.
    private func touchTap(id: PhotoAssetID, held: EventModifiers) {
        select(id: id, flags: Self.touchModifiers(held, isSelectionMode: isSelectionMode))
        // Selection mode and Command or Shift clicks build a selection; they never open.
        let canOpen = !isSelectionMode && held.isDisjoint(with: [.command, .shift])
        if doubleTap.completes(on: id, at: .now, canOpen: canOpen) { onOpen(id) }
    }

    private func select(id: PhotoAssetID, flags: EventModifiers) {
        // Resolve at delivery time: an import can replace the browsing window between taps.
        guard let index = collection.items.firstIndex(where: { $0.id == id }) else { return }
        var modifiers: LibrarySelectionModel.Modifiers = []
        if flags.contains(.command) { modifiers.insert(.command) }
        if flags.contains(.shift) { modifiers.insert(.shift) }
        if collection.isPortableWindowed {
            // Single authority: the query controller owns portable selection; the collection
            // mirrors it so grid, filmstrip, keyboard, culling, and open stay coherent.
            viewModel.selectPortableItem(at: index, modifiers: modifiers)
            viewModel.loadMorePortableIfNeeded(currentIndex: index)
        } else {
            collection.select(at: index, modifiers: modifiers)
        }
    }
}

extension LibraryGridView {
    /// Shift extends a range and Command toggles, as on the Mac. In selection mode a bare tap
    /// toggles, since there is no key to hold.
    static func touchModifiers(
        _ held: EventModifiers, isSelectionMode: Bool
    ) -> EventModifiers {
        let meaningful = held.intersection([.command, .shift])
        return meaningful.isEmpty && isSelectionMode ? .command : meaningful
    }
}

/// Recognizes a double tap from the grid's single taps, so a single tap never waits to learn
/// whether a second follows. Only consecutive taps on one photo count: a recognizer per cell
/// would also pair two taps with another photo tapped between them.
struct LibraryDoubleTap {
    static let interval: Duration = .milliseconds(400)

    private var previous: (id: PhotoAssetID, at: ContinuousClock.Instant)?

    mutating func completes(
        on id: PhotoAssetID, at instant: ContinuousClock.Instant, canOpen: Bool
    ) -> Bool {
        guard canOpen else {
            previous = nil
            return false
        }
        if let previous, previous.id == id, previous.at.duration(to: instant) <= Self.interval {
            self.previous = nil
            return true
        }
        previous = (id, instant)
        return false
    }
}

/// Non-blocking progress for a multi-photo package import, shown above the grid while photos
/// arrive. The status bar keeps its text; this makes the running import hard to miss.
private struct LibraryImportProgressBar: View {
    let viewModel: AppViewModel

    var body: some View {
        #if os(iOS)
            // There is no status bar here, so every Photos import shows its progress.
            if let progress = viewModel.photosImportCoordinator.progress {
                photosProgress(progress)
            }
        #endif
        if let progress = viewModel.libraryPresentation.importProgress, progress.total > 1 {
            HStack(spacing: 10) {
                ProgressView(value: progress.fraction)
                    .frame(width: 160)
                    .controlSize(.small)
                Text("Importing \(progress.processed) of \(progress.total)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                if let name = progress.currentName {
                    Text(name)
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
                Button("Cancel") { viewModel.cancelLibraryImport() }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .help("Stop importing. Photos already imported stay in the Library.")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
            .background(KromoraTheme.secondaryChrome)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(
                "Importing \(progress.processed) of \(progress.total) photos"
            )
            Divider()
        }
    }

    #if os(iOS)
        @ViewBuilder
        private func photosProgress(_ progress: PhotosImportProgress) -> some View {
            HStack(spacing: 10) {
                ProgressView(value: progress.fraction)
                    .frame(maxWidth: 160)
                Text("Importing \(progress.processed) of \(progress.total)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button("Cancel") { viewModel.photosImportCoordinator.cancel() }
                    .frame(minHeight: 44)
                    .accessibilityLabel("Cancel Photos import")
            }
            .padding(.horizontal, 16)
            .background(KromoraTheme.secondaryChrome)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("photos-import-progress")
            Divider()
        }
    #endif
}

/// Resolves the persisted Library grid photo to the row that should sit at the top of
/// the viewport after a remount, relaunch, or column-count change.
enum LibraryGridScrollAnchor {
    static func resolvedID(current: PhotoAssetID?, persistedRaw: String) -> PhotoAssetID? {
        if let current { return current }
        guard !persistedRaw.isEmpty else { return nil }
        return PhotoAssetID(rawValue: persistedRaw)
    }

    /// Empty entries can mean the library has not loaded yet, so a missing ID is stale
    /// only after at least one photo is present.
    static func shouldClearMissingAnchor(_ id: PhotoAssetID, entryIDs: [PhotoAssetID]) -> Bool {
        !entryIDs.isEmpty && !entryIDs.contains(id)
    }

    static func rowID(
        for id: PhotoAssetID,
        entries: [ImageCollection.ThumbnailEntry],
        columns: Int,
        layout: LibraryGridLayout
    ) -> LibraryGridRowModel.ID? {
        guard columns > 0, let anchorIndex = entries.firstIndex(where: { $0.id == id })
        else { return nil }
        let rowStart = layout.row(containingItemIndex: anchorIndex, columns: columns) * columns
        guard entries.indices.contains(rowStart) else { return nil }
        return LibraryGridRowModel.ID(firstAsset: entries[rowStart].id, columns: columns)
    }
}

/// One laid-out row, identified by its first asset and the column count so inserted or removed
/// items elsewhere in the library do not rebuild unrelated rows.
struct LibraryGridRowModel: Identifiable {
    struct ID: Hashable {
        let firstAsset: PhotoAssetID
        let columns: Int
    }

    let id: ID
    let indices: Range<Int>

    /// Builds models only for the rows in `window`; work is O(window), not O(itemCount).
    static func rows(
        in window: Range<Int>, itemCount: Int, columns: Int,
        entries: [ImageCollection.ThumbnailEntry]
    ) -> [LibraryGridRowModel] {
        guard itemCount > 0, columns > 0 else { return [] }
        return window.compactMap { row in
            let start = row * columns
            guard start < itemCount else { return nil }
            return LibraryGridRowModel(
                id: ID(firstAsset: entries[start].id, columns: columns),
                indices: start..<min(itemCount, start + columns)
            )
        }
    }
}

private struct LibraryGridRow: View {
    let indices: Range<Int>
    let entries: [ImageCollection.ThumbnailEntry]
    @Bindable var collection: ImageCollection
    let settings: KromoraSettings
    let cellEdge: Double
    /// The row height `LibraryGridLayout` budgets for. The row is pinned to it so the gap rows
    /// that stand in for unrealized rows match the realized ones exactly.
    let rowHeight: CGFloat
    let spacing: Double
    let admittedThumbnailIDs: [PhotoAssetID]
    let onSelect: (PhotoAssetID, EventModifiers) -> Void
    let onOpen: (PhotoAssetID) -> Void
    var isSelectionMode = false
    var cellStyle = LibraryGridCell.Style.captioned
    var onInfo: (PhotoAssetID) -> Void = { _ in }
    var onExport: ((PhotoAssetID) -> Void)?
    /// Touch only: a tap on a cell, which selects and may open.
    var onTouchTap: (PhotoAssetID, EventModifiers) -> Void = { _, _ in }
    let viewModel: AppViewModel
    var onAppearIndex: ((Int) -> Void)? = nil

    var body: some View {
        HStack(alignment: .top, spacing: CGFloat(spacing)) {
            ForEach(Array(entries[indices])) { entry in
                if let resolved = collection.resolvedItem(for: entry) {
                    let item = resolved.item
                    LibraryGridCell(
                        item: item,
                        settings: settings,
                        isSelected: collection.selection.selectedIDs.contains(item.id),
                        isActive: collection.selection.activeID == item.id,
                        edge: cellEdge,
                        style: cellStyle,
                        fadesInThumbnail: viewModel.photosImportCoordinator.arrivedAssetIDs
                            .contains(item.id)
                    )
                    .frame(width: CGFloat(cellEdge))
                    .onAppear {
                        item.markLibraryLayoutPresented()
                        // Make the cell callback order-independent: SwiftUI may deliver a child's
                        // appearance before its row's appearance. The fast preview starts here;
                        // edited renders are admitted for the whole viewport so a missing
                        // `onAppear` cannot leave a visible photo blank or unedited.
                        collection.beginThumbnailDemand()
                        collection.requestThumbnail(for: item.id, requestsEditedThumbnail: false)
                        onAppearIndex?(resolved.index)
                    }
                    .onDisappear {
                        guard !admittedThumbnailIDs.contains(item.id) else { return }
                        collection.releaseThumbnail(for: item.id)
                    }
                    #if os(macOS)
                        .overlay {
                            LibraryCellClickSurface(
                                onSelect: { onSelect(item.id, $0) },
                                onOpen: { onOpen(item.id) },
                                onOpenFrame: { frame in
                                    viewModel.libraryHandoff.pendingOpenFrame = frame.map {
                                        CGRect(
                                            x: $0.minX, y: $0.minY, width: cellEdge,
                                            height: cellEdge)
                                    }
                                },
                                isSelected: collection.selection.selectedIDs.contains(item.id),
                                makeDrag: {
                                    LibraryPhotoDrag(
                                        providers: viewModel.libraryDragProviders(
                                            startingAt: item.id),
                                        preview: item.thumbnail.map(AppKitRasterDisplay.nsImage)
                                    )
                                }
                            )
                            .accessibilityHidden(true)
                        }
                    #endif
                    .background {
                        // Only the return target reports its frame, so scrolling stays free.
                        if viewModel.libraryHandoff.returnTargetID == item.id {
                            Color.clear.onGeometryChange(for: CGRect.self) {
                                let frame = $0.frame(in: .global)
                                return CGRect(
                                    x: frame.minX, y: frame.minY, width: cellEdge, height: cellEdge)
                            } action: { frame in
                                viewModel.libraryHandoff.updateReturnCellFrame(frame, for: item.id)
                            }
                        }
                    }
                    #if os(macOS)
                        .overlay {
                            LibraryContextClickRetarget {
                                viewModel.retargetLibrarySelection(toContext: item.id)
                            }
                            .accessibilityHidden(true)
                        }
                    #endif
                    #if os(iOS)
                        // A touch selects, which updates the preview; a double tap opens Edit.
                        // Selection mode keeps the explicit multi-select toggle behavior.
                        .gesture(ModifierTapGesture { onTouchTap(item.id, $0) })
                        .hoverEffect(.highlight)
                        .contextMenu {
                            PhotoActionMenu(
                                viewModel: viewModel, photoID: item.id,
                                onExport: onExport.map { export in { export(item.id) } },
                                onEdit: { onOpen(item.id) }, onInfo: { onInfo(item.id) })
                        }
                        .accessibilityAction {
                            onSelect(item.id, isSelectionMode ? [.command] : [])
                        }
                        .accessibilityAction(named: "Edit") { onOpen(item.id) }
                    #else
                        .contextMenu {
                            LibraryContextMenuItems(viewModel: viewModel, photoID: item.id)
                        }
                        .accessibilityAction { onOpen(item.id) }
                    #endif
                    .accessibilityAddTraits(
                        collection.selection.selectedIDs.contains(item.id) ? .isSelected : []
                    )
                    #if os(macOS)
                        .accessibilityHint("Double-click to edit")
                    #else
                        .accessibilityHint(
                            isSelectionMode
                                ? "Tap to toggle selection" : "Tap to preview this photo"
                        )
                        .accessibilityLabel(
                            LibraryGridCell.accessibilityLabel(
                                displayName: item.displayName,
                                rating: item.asset.rating,
                                flag: item.asset.flag,
                                isSelected: collection.selection.selectedIDs.contains(item.id),
                                isActive: collection.selection.activeID == item.id,
                                isSelectionMode: isSelectionMode))
                    #endif
                }
            }
        }
        // Pin each row to the height `LibraryGridLayout` budgets for: without names the caption
        // block is shorter than the budget and a badge makes one row taller than its neighbours,
        // which would make the scroll extent depend on which rows are realized.
        .frame(
            maxWidth: .infinity, minHeight: rowHeight, maxHeight: rowHeight, alignment: .topLeading)
    }
}

private struct LibraryEmptyState: View {
    @Bindable var collection: ImageCollection
    let viewModel: AppViewModel

    var body: some View {
        VStack(spacing: 10) {
            Image(
                systemName: collection.items.isEmpty
                    ? "photo.on.rectangle.angled" : "line.3.horizontal.decrease.circle"
            )
            .font(.system(size: 32))
            .foregroundStyle(.secondary)
            Text(
                collection.items.isEmpty
                    ? "No photos in this library" : "No photos match these filters"
            )
            .font(.headline)
            if collection.filter.isFiltered {
                Button("Clear filters") { collection.clearFilter() }
                    .neutralActionButton()
            } else if collection.items.isEmpty {
                Text("Import photos to start a library, or try the bundled sample photos.")
                    .font(.callout)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
                HStack {
                    importButton
                        .buttonStyle(.borderedProminent)
                        .disabled(!viewModel.canImportIntoPortableLibrary)
                    Button("Try sample library") {
                        viewModel.openImages(urls: StarterSampleLibrary.urls)
                    }
                    .neutralActionButton()
                    .disabled(!viewModel.canImportIntoPortableLibrary)
                }
            }
        }
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }

    /// People expect the Photos app on iPhone and iPad; Files has its own toolbar entry there.
    private var importButton: some View {
        #if os(iOS)
            Button("Import from Photos") { viewModel.importFromPhotos() }
        #else
            Button("Import photos…") { viewModel.openImageDialog() }
        #endif
    }
}
