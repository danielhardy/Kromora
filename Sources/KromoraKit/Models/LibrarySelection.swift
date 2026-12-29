import Foundation

/// The modifier-aware selection state used by the library grid.
///
/// `activeID` is the one photo that owns the edit handoff. It is deliberately separate from
/// `selectedIDs`, which may contain a batch for later culling or editing operations. `anchorID`
/// is the stable end of a range selection, matching the way native macOS lists extend a selection
/// from the last ordinary click.
struct LibrarySelectionModel: Equatable, Sendable {
    struct Modifiers: OptionSet, Sendable, Hashable {
        let rawValue: Int

        static let command = Modifiers(rawValue: 1 << 0)
        static let shift = Modifiers(rawValue: 1 << 1)
    }

    private(set) var selectedIDs: Set<PhotoAssetID> = []
    private(set) var activeID: PhotoAssetID?
    private(set) var anchorID: PhotoAssetID?
    private var selectionOrder: [PhotoAssetID] = []

    init() {}

    var isEmpty: Bool { selectedIDs.isEmpty }

    /// Apply one click using native macOS list semantics:
    ///
    /// - ordinary click replaces the selection and establishes a new range anchor;
    /// - Command-click toggles one item and makes it active;
    /// - Shift-click extends from the anchor, preserving an existing discontiguous selection.
    mutating func click(
        _ id: PhotoAssetID,
        in orderedIDs: [PhotoAssetID],
        modifiers: Modifiers = []
    ) {
        guard orderedIDs.contains(id) else { return }

        if modifiers.contains(.shift) {
            let rangeAnchor = anchorID.flatMap { orderedIDs.contains($0) ? $0 : nil }
                ?? activeID.flatMap { orderedIDs.contains($0) ? $0 : nil }
                ?? id
            let range = contiguousRange(from: rangeAnchor, to: id, in: orderedIDs)
            selectedIDs.formUnion(range)
            selectionOrder = orderedIDs.filter { selectedIDs.contains($0) }
            activeID = id
            anchorID = rangeAnchor
            return
        }

        if modifiers.contains(.command) {
            if selectedIDs.contains(id) {
                selectedIDs.remove(id)
                selectionOrder.removeAll { $0 == id }
                activeID = selectionOrder.last
                anchorID = activeID
            } else {
                selectedIDs.insert(id)
                selectionOrder.append(id)
                activeID = id
                anchorID = id
            }
            return
        }

        selectedIDs = [id]
        selectionOrder = [id]
        activeID = id
        anchorID = id
    }

    mutating func selectAll(in orderedIDs: [PhotoAssetID]) {
        selectedIDs = Set(orderedIDs)
        selectionOrder = orderedIDs
        if let activeID, selectedIDs.contains(activeID) {
            anchorID = anchorID.flatMap { selectedIDs.contains($0) ? $0 : nil } ?? activeID
        } else {
            activeID = orderedIDs.first
            anchorID = activeID
        }
    }

    /// Replace the selection with the package authority's ids, loaded or not. `orderedIDs` is the
    /// selection in display order; ids outside the loaded window stay selected so a page load
    /// never narrows a cross-page selection.
    mutating func adopt(_ orderedIDs: [PhotoAssetID], active: PhotoAssetID?) {
        selectedIDs = Set(orderedIDs)
        selectionOrder = orderedIDs
        activeID = active.flatMap { selectedIDs.contains($0) ? $0 : nil } ?? orderedIDs.last
        anchorID = activeID
    }

    /// Make an item the keyboard focus while retaining any multi-selection that is still useful.
    /// This is used when a filter hides the previous active item; hidden selected IDs remain in the
    /// model and are not confused with culling state.
    mutating func focus(_ id: PhotoAssetID, in orderedIDs: [PhotoAssetID]) {
        guard orderedIDs.contains(id) else { return }
        if !selectedIDs.contains(id) {
            selectedIDs.insert(id)
            selectionOrder.append(id)
        }
        activeID = id
        anchorID = id
    }

    mutating func clear() {
        selectedIDs.removeAll()
        selectionOrder.removeAll()
        activeID = nil
        anchorID = nil
    }

    /// Drop IDs removed by a rescan without allowing a stale selection or edit target to survive.
    mutating func reconcile(with orderedIDs: [PhotoAssetID]) {
        let available = Set(orderedIDs)
        selectedIDs = selectedIDs.intersection(available)
        selectionOrder = selectionOrder.filter { selectedIDs.contains($0) }

        if let activeID, selectedIDs.contains(activeID) {
            self.activeID = activeID
        } else {
            self.activeID = selectionOrder.last ?? orderedIDs.first(where: { selectedIDs.contains($0) })
        }
        if let anchorID, selectedIDs.contains(anchorID) {
            self.anchorID = anchorID
        } else {
            self.anchorID = self.activeID
        }
    }

    func orderedIDs(from orderedIDs: [PhotoAssetID]) -> [PhotoAssetID] {
        orderedIDs.filter { selectedIDs.contains($0) }
    }

    private func contiguousRange(
        from start: PhotoAssetID,
        to end: PhotoAssetID,
        in orderedIDs: [PhotoAssetID]
    ) -> [PhotoAssetID] {
        guard let startIndex = orderedIDs.firstIndex(of: start),
              let endIndex = orderedIDs.firstIndex(of: end) else { return [end] }
        let bounds = min(startIndex, endIndex)...max(startIndex, endIndex)
        return Array(orderedIDs[bounds])
    }
}

/// Geometry shared by the library grid and its performance test. Cells are uniform squares, so
/// the position of every item depends only on its index and the viewport width — never on aspect
/// ratios, crops, or thumbnails that arrive later. The view uses a `LazyVStack` of fixed-height
/// rows for virtualization; this value type keeps the arithmetic deterministic and makes a
/// synthetic 1,000-item profile independent of SwiftUI's view-hosting machinery.
struct LibraryGridLayout: Sendable, Equatable {
    struct Metrics: Sendable, Equatable {
        let columns: Int
        /// Edge of each square thumbnail, in points.
        let cellEdge: Double
    }

    /// Space under a thumbnail: the cell's 6pt stack spacing plus one caption line.
    static let captionBlock = 22.0

    let minimumCellEdge: Double
    let maximumCellEdge: Double
    let spacing: Double
    let prefetchRows: Int
    /// Space under each thumbnail; zero where nothing is written under a photo.
    let captionHeight: Double
    /// A set column count, for grids that choose columns by window shape rather than cell size.
    let fixedColumns: Int?

    init(
        minimumCellEdge: Double = 200,
        maximumCellEdge: Double = 300,
        spacing: Double = 12,
        prefetchRows: Int = 2,
        captionHeight: Double = LibraryGridLayout.captionBlock,
        fixedColumns: Int? = nil
    ) {
        self.minimumCellEdge = max(1, minimumCellEdge)
        self.maximumCellEdge = max(self.minimumCellEdge, maximumCellEdge)
        self.spacing = max(0, spacing)
        self.prefetchRows = max(0, prefetchRows)
        self.captionHeight = max(0, captionHeight)
        self.fixedColumns = fixedColumns.map { max(1, $0) }
    }

    /// Fit as many columns as keep every cell at least `minimumCellEdge`, then divide the row
    /// evenly and clamp to `maximumCellEdge`. Edges therefore stay within 200-300 pt at every
    /// width wide enough for one minimum cell, and every row has the same height. Below that
    /// width the single column shrinks to fit.
    func metrics(for width: Double) -> Metrics {
        let available = max(0, width)
        let columns =
            fixedColumns
            ?? max(1, Int(((available + spacing) / (minimumCellEdge + spacing)).rounded(.down)))
        let stretched = (available - spacing * Double(columns - 1)) / Double(columns)
        if fixedColumns != nil {
            return Metrics(columns: columns, cellEdge: max(1, stretched))
        }
        return Metrics(columns: columns, cellEdge: min(maximumCellEdge, max(1, stretched)))
    }

    func rowHeight(for metrics: Metrics) -> Double {
        metrics.cellEdge + captionHeight
    }

    /// The row containing an item index. The grid anchors its scroll position to a stable
    /// asset ID and resolves that ID to this row at the current column count, so a width
    /// change (rotation, an iPad resize) keeps the same photo at the top of the viewport
    /// instead of the same row number.
    func row(containingItemIndex index: Int, columns: Int) -> Int {
        guard columns > 0 else { return 0 }
        return max(0, index) / columns
    }

    func rowCount(itemCount: Int, columns: Int) -> Int {
        guard itemCount > 0 else { return 0 }
        return (itemCount + columns - 1) / columns
    }

    /// Rows to materialize for a viewport whose first intersecting row is `firstVisibleRow`:
    /// the visible rows plus `prefetchRows` on each side. The size depends on the viewport, never
    /// on `rowCount`, so row-model work stays flat as the collection grows.
    func rowWindow(rowCount: Int, firstVisibleRow: Int, viewportHeight: Double, pitch: Double) -> Range<Int> {
        guard rowCount > 0, pitch > 0 else { return 0..<0 }
        let first = min(rowCount - 1, max(0, firstVisibleRow))
        let visible = Int((max(0, viewportHeight) / pitch).rounded(.up)) + 1
        let start = max(0, first - prefetchRows)
        let end = min(rowCount, first + visible + prefetchRows)
        return start..<max(start, end)
    }

    /// Item indices whose rows intersect the viewport, expanded by `prefetchRows`.
    ///
    /// `contentOrigin` is the first row's y position inside the scroll content. Results stay in
    /// source order so the scheduler paints the top of the window first. A zero-height first
    /// layout still admits the leading prefetch window, because that is the frame the user is
    /// about to see.
    func visibleIndices(
        itemCount: Int,
        width: Double,
        viewportHeight: Double,
        scrollOffset: Double,
        contentOrigin: Double = 0
    ) -> Range<Int> {
        guard itemCount > 0 else { return 0..<0 }
        let metrics = metrics(for: width)
        let rows = rowCount(itemCount: itemCount, columns: metrics.columns)
        let pitch = rowHeight(for: metrics) + spacing

        let top = max(0, scrollOffset) - contentOrigin
        let bottom = top + max(0, viewportHeight)
        let firstVisible = min(rows - 1, max(0, Int(floor(top / pitch))))
        let lastVisible = min(rows - 1, max(firstVisible, Int(floor(bottom / pitch))))
        let first = max(0, firstVisible - prefetchRows)
        let last = min(rows - 1, lastVisible + prefetchRows)
        let start = min(itemCount, first * metrics.columns)
        let end = min(itemCount, (last + 1) * metrics.columns)
        return start..<max(start, end)
    }

    /// Normalize malformed or extreme source geometry to a useful bounded display ratio. The
    /// source dimensions remain untouched; this only protects persisted ratios from corrupt metadata.
    static func normalizedAspectRatio(_ ratio: Double) -> Double {
        guard ratio.isFinite, ratio > 0 else { return 4.0 / 3.0 }
        return min(max(ratio, 0.35), 3.0)
    }

    /// Return the aspect ratio of the pixels presented by the library thumbnail. A crop rectangle
    /// is normalized to the oriented source image, so its width/height must be multiplied by the
    /// source pixel ratio before it can be published as the asset's presented ratio.
    static func presentedAspectRatio(
        sourceAspectRatio: Double,
        crop: CropAdjustments,
        rotation: ImageRotation = .zero
    ) -> Double {
        let unrotatedSourceRatio = normalizedAspectRatio(sourceAspectRatio)
        let sourceRatio = rotation.swapsDimensions ? 1 / unrotatedSourceRatio : unrotatedSourceRatio
        guard !crop.isIdentity,
              let rect = crop.normalizedRect,
              rect.width.isFinite, rect.height.isFinite,
              rect.width > 0, rect.height > 0
        else {
            return sourceRatio
        }

        return normalizedAspectRatio(sourceRatio * Double(rect.width / rect.height))
    }
}
