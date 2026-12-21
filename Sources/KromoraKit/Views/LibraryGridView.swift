#if os(macOS)
import AppKit
import SwiftUI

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

    private let layout = LibraryGridLayout()
    private let contentPadding: Double = 16
    @SceneStorage("libraryFacetSidebarPresented") private var isFacetSidebarPresented = false
    /// Coarse scroll position: the first row intersecting the viewport. Only changes when the
    /// viewport crosses a row boundary, so scrolling inside a row never re-runs this body.
    @State private var firstVisibleRow = 0
    @State private var admittedThumbnailIDs: [PhotoAssetID] = []

    var body: some View {
        let _ = RenderDiagnostics.noteGridBody()
        let entries = collection.thumbnailEntries

        return VStack(spacing: 0) {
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
                .accessibilityHint(
                    "Move managed originals to the macOS Trash; keep referenced originals"
                )
                // `deletionCandidates` copies asset names for the confirmation sheet. The
                // button only needs to know whether a selection exists.
                .disabled(collection.selection.selectedIDs.isEmpty && collection.selection.activeID == nil)
                .padding(.horizontal, 12)
            }
            .background(KromoraTheme.secondaryChrome)
            Divider()
            LibraryImportProgressBar(viewModel: viewModel)
            HStack(spacing: 0) {
            GeometryReader { geometry in
                if entries.isEmpty {
                    LibraryEmptyState(collection: collection, viewModel: viewModel)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    let contentWidth = max(1, geometry.size.width - contentPadding * 2)
                    let metrics = layout.metrics(for: contentWidth)
                    let pitch = layout.rowHeight(for: metrics) + layout.spacing
                    let rowCount = layout.rowCount(itemCount: entries.count, columns: metrics.columns)
                    let window = 0..<rowCount
                    let rows = LibraryGridRowModel.rows(
                        in: window, itemCount: entries.count, columns: metrics.columns, entries: entries)
                    let rowHeight = CGFloat(layout.rowHeight(for: metrics))
                    let spacing = CGFloat(layout.spacing)
                    let visibleIDs = visibleThumbnailIDs(
                        entries: entries,
                        width: contentWidth,
                        viewportHeight: geometry.size.height,
                        pitch: pitch
                    )
                    ScrollView {
                        // Every row is declared; LazyVStack realizes only those near the viewport.
                        // Swapping rows for gap spacers as the scroll position changed made the
                        // pane's hosting view re-invalidate its constraints until AppKit aborted
                        // (see the Library grid note in docs/architecture/engineering.md).
                        LazyVStack(alignment: .leading, spacing: spacing) {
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
                                    viewModel: viewModel,
                                    onAppearIndex: { viewModel.loadMorePortableIfNeeded(currentIndex: $0) }
                                )
                            }
                        }
                        .padding(CGFloat(contentPadding))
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
                    .onScrollGeometryChange(for: Int.self) { scroll in
                        // Reduce the continuous offset to a row index so the action fires only
                        // when the viewport crosses a row boundary.
                        let top = max(0, scroll.contentOffset.y + scroll.contentInsets.top - contentPadding)
                        return Int(top / pitch)
                    } action: { _, row in
                        firstVisibleRow = row
                    }
                    .accessibilityLabel("\(collection.portableTotalCount ?? collection.items.count) photos")
                    .background(KromoraTheme.windowBackground)
                }
            }
            if isFacetSidebarPresented, collection.isPortableWindowed {
                HStack(spacing: 0) {
                    Divider()
                    LibraryFacetSidebar(viewModel: viewModel)
                }
                .transition(accessibilityReduceMotion ? .opacity : .move(edge: .trailing))
            }
            }
            .clipped()
            .animation(
                accessibilityReduceMotion ? nil : .smooth(duration: 0.25),
                value: isFacetSidebarPresented
            )
        }
        .background(KromoraTheme.windowBackground)
        .onAppear {
            RenderDiagnostics.noteGridMount()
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

    private func visibleThumbnailIDs(
        entries: [ImageCollection.ThumbnailEntry],
        width: Double,
        viewportHeight: Double,
        pitch: Double
    ) -> [PhotoAssetID] {
        layout.visibleIndices(
            itemCount: entries.count,
            width: width,
            viewportHeight: viewportHeight,
            // Half a row past the boundary keeps the floor() in the layout stable.
            scrollOffset: contentPadding + (Double(firstVisibleRow) + 0.5) * pitch,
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

    private func select(id: PhotoAssetID, flags: NSEvent.ModifierFlags) {
        // Resolve at delivery time: an import can replace the browsing window between clicks.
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

/// Non-blocking progress for a multi-photo package import, shown above the grid while photos
/// arrive. The status bar keeps its text; this makes the running import hard to miss.
private struct LibraryImportProgressBar: View {
    let viewModel: AppViewModel

    var body: some View {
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
        in window: Range<Int>, itemCount: Int, columns: Int, entries: [ImageCollection.ThumbnailEntry]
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
    let onSelect: (PhotoAssetID, NSEvent.ModifierFlags) -> Void
    let onOpen: (PhotoAssetID) -> Void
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
                        edge: cellEdge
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
                    .overlay {
                        LibraryCellClickSurface(
                            onSelect: { onSelect(item.id, $0) },
                            onOpen: { onOpen(item.id) },
                            onOpenFrame: { frame in
                                viewModel.libraryHandoff.pendingOpenFrame = frame.map {
                                    CGRect(x: $0.minX, y: $0.minY, width: cellEdge, height: cellEdge)
                                }
                            },
                            isSelected: collection.selection.selectedIDs.contains(item.id),
                            makeDrag: {
                                LibraryPhotoDrag(
                                    providers: viewModel.libraryDragProviders(startingAt: item.id),
                                    preview: item.thumbnail.map(AppKitRasterDisplay.nsImage)
                                )
                            }
                        )
                        .accessibilityHidden(true)
                    }
                    .background {
                        // Only the return target reports its frame, so scrolling stays free.
                        if viewModel.libraryHandoff.returnTargetID == item.id {
                            Color.clear.onGeometryChange(for: CGRect.self) {
                                let frame = $0.frame(in: .global)
                                return CGRect(x: frame.minX, y: frame.minY, width: cellEdge, height: cellEdge)
                            } action: { frame in
                                viewModel.libraryHandoff.updateReturnCellFrame(frame, for: item.id)
                            }
                        }
                    }
                    .overlay {
                        LibraryContextClickRetarget {
                            viewModel.retargetLibrarySelection(toContext: item.id)
                        }
                        .accessibilityHidden(true)
                    }
                    .contextMenu { LibraryContextMenuItems(viewModel: viewModel, photoID: item.id) }
                    .accessibilityAction { onOpen(item.id) }
                    .accessibilityAddTraits(
                        collection.selection.selectedIDs.contains(item.id) ? .isSelected : []
                    )
                    .accessibilityHint("Double-click to edit")
                }
            }
        }
        // Pin each row to the height `LibraryGridLayout` budgets for: without names the caption
        // block is shorter than the budget and a badge makes one row taller than its neighbours,
        // which would make the scroll extent depend on which rows are realized.
        .frame(maxWidth: .infinity, minHeight: rowHeight, maxHeight: rowHeight, alignment: .topLeading)
    }
}

private struct LibraryEmptyState: View {
    @Bindable var collection: ImageCollection
    let viewModel: AppViewModel

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: collection.items.isEmpty ? "photo.on.rectangle.angled" : "line.3.horizontal.decrease.circle")
                .font(.system(size: 32))
                .foregroundStyle(.secondary)
            Text(collection.items.isEmpty ? "No photos in this library" : "No photos match these filters")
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
                    Button("Import photos…") { viewModel.openImageDialog() }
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
}

private struct LibraryGridCell: View {
    @Bindable var item: ImageCollection.Item
    let settings: KromoraSettings
    let isSelected: Bool
    let isActive: Bool
    let edge: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            thumbnail
                .frame(width: CGFloat(edge), height: CGFloat(edge))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .opacity(item.asset.flag == .reject ? 0.35 : 1)
                .overlay(alignment: .topLeading) {
                    if item.asset.flag == .reject {
                        Label("Rejected", systemImage: "xmark.circle.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 4)
                            .background(.red.opacity(0.9), in: Capsule())
                            .padding(7)
                    }
                }
            .overlay {
                if isActive || isSelected {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(
                            isActive ? KromoraTheme.primaryAccent : KromoraTheme.primaryAccent.opacity(0.7),
                            lineWidth: isActive ? 3 : 2
                        )
                }
            }

            HStack(spacing: 5) {
                if settings.showPhotoNames {
                    Text(item.displayName)
                        .font(.caption)
                        .foregroundStyle(isActive ? .primary : .secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityLabel(item.displayName)
                }
                Spacer(minLength: 0)
                stateBadges
            }
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var thumbnail: some View {
        if let thumbnail = item.thumbnail {
            Image(decorative: thumbnail, scale: 1)
                .resizable()
                // Cells are uniform squares like the filmstrip's: every raster fills and clips,
                // so the arrival of original or edited pixels never changes the layout.
                .aspectRatio(contentMode: .fill)
                .frame(width: CGFloat(edge), height: CGFloat(edge))
                .clipped()
        } else if item.asset.thumbnailState == .failed {
            Rectangle()
                .fill(Color.secondary.opacity(0.12))
                .overlay {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                }
        } else {
            Rectangle()
                .fill(Color.secondary.opacity(0.12))
                .overlay {
                    if item.asset.thumbnailState == .loading {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Image(systemName: "photo")
                            .font(.title2)
                            .foregroundStyle(.tertiary)
                    }
                }
        }
    }

    private var stateBadges: some View {
        HStack(spacing: 5) {
            if item.asset.rating > 0 {
                HStack(spacing: 2) {
                    Image(systemName: "star.fill")
                    Text("\(item.asset.rating)")
                }
                .foregroundStyle(.yellow)
                .accessibilityLabel("Rating \(item.asset.rating) of 5")
            }
            switch item.asset.flag {
            case .pick:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            case .reject:
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.red)
            case .none:
                EmptyView()
            }
        }
        .font(.caption2.weight(.semibold))
        .frame(minWidth: 14)
    }
}
#endif
