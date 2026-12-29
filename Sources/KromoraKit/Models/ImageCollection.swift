import Foundation
import CoreGraphics
import ImageIO
import Observation

/// Package-backed presentation state for the library.
///
/// Durable membership, originals, culling state, and import outcomes belong to
/// `PortableLibrarySession`. This type only owns the bounded window consumed by the
/// existing SwiftUI grid/filmstrip and its thumbnail admission policy.
///
/// Migrated to Observation (KRMA-521): thumbnail arrivals, metadata, and scan ticks publish
/// through this object's own observation boundary. Views observe the collection directly
/// through `@Bindable` instead of through AppViewModel's former root notification fan-in.
@MainActor
@Observable
final class ImageCollectionPresentationModel {
    typealias OriginalThumbnailProvider = @Sendable (
        URL?, Data?, String?, PortablePhotoIdentity, ThumbnailFrameStore?, FrameLookupLedger,
        FrameLookupSurface
    ) async -> CGImage?
    enum LibrarySourceKind: String, Sendable, Equatable { case managed }

    struct DeletionCandidate: Identifiable, Sendable, Equatable {
        let id: PhotoAssetID
        let displayName: String
        let url: URL?
        let sourceKind: LibrarySourceKind
        /// Carried so a candidate without a loaded row (an unloaded package selection) can be removed.
        var portableIdentity: PortablePhotoIdentity?
        var isManaged: Bool { true }
    }

    struct PhotoImportItem: Sendable, Equatable {
        let name: String
        let data: Data
        let localIdentifier: String?
        let contentDigest: String

        init(
            name: String, data: Data, localIdentifier: String? = nil,
            contentDigest: String? = nil, calculateContentDigest: Bool = true
        ) {
            self.name = name
            self.data = data
            self.localIdentifier = localIdentifier
            self.contentDigest = contentDigest
                ?? (calculateContentDigest ? PhotoAssetID.contentDigest(data) : "")
        }
    }

    struct ThumbnailEntry: Identifiable, Equatable {
        let id: PhotoAssetID
        let itemIndex: Int?
        var isPlaceholder: Bool { false }
    }

    @Observable
    final class Item: Identifiable {
        var asset: PhotoAsset
        private var displayedThumbnail: CGImage?
        @ObservationIgnored var presentationChangeLedger: PresentationChangeLedger?
        @ObservationIgnored private var pendingThumbnailSource: PresentationRasterSource?
        @MainActor var thumbnail: CGImage? {
            get { displayedThumbnail }
            set {
                displayedThumbnail = newValue
                if let newValue {
                    onThumbnailAssignment?(newValue)
                    recordThumbnailAssignmentIfNeeded(source: pendingThumbnailSource ?? .settled)
                }
            }
        }
        /// Optional observation seam used by relaunch tests to record the rasters that reach a cell.
        @MainActor var onThumbnailAssignment: (@MainActor @Sendable (CGImage) -> Void)?
        var metadata: ImageMetadata?
        var subfolder: String
        private var displayNameOverride: String?
        private var originalThumbnail: CGImage?
        private var editedThumbnailImage: CGImage?
        private var editedThumbnailUsesFallback = false
        private var storedEditedFrameMetadata: PresentationFrameMetadata?
        private(set) var editedThumbnailRevision: String?
        private var presentedCrop = CropAdjustments.neutral
        private var presentedRotation = ImageRotation.zero
        /// True once a document's crop/rotation has been installed. From then on the live values,
        /// not the package summary's published ratio, define the cell shape (a reset to identity
        /// must return the cell to the source shape).
        private var hasLivePresentedGeometry = false
        private var hasAppearedInLibraryGrid = false

        var id: PhotoAssetID { asset.id }
        var url: URL? { asset.url }
        var displayName: String { displayNameOverride ?? asset.displayName }
        var imageData: Data? { asset.source.data }
        var dataFingerprint: String? { asset.source.fingerprint.sampleDigest }
        var thumbnailNativeExtent: CGSize {
            guard let dimensions = asset.dimensions,
                  dimensions.width > 0, dimensions.height > 0 else { return .zero }
            return CGSize(width: dimensions.width, height: dimensions.height)
        }
        var hasResolvedLibraryAspect: Bool {
            if let dimensions = asset.dimensions, dimensions.width > 0, dimensions.height > 0 {
                return true
            }
            return Self.isUsableRatio(asset.presentedAspectRatio)
        }
        /// Edited pixels are rendered with the cell's own crop and rotation, so they fill the
        /// frame. The original — and any fallback — keeps its source geometry and stays fitted
        /// inside it. A stale edited raster stays filled while its replacement renders; only the
        /// absence of edited pixels (never edited, reset to identity, render failed) fits.
        var shouldFillLibraryThumbnail: Bool {
            editedThumbnailImage != nil && !editedThumbnailUsesFallback
        }
        var originalThumbnailForPresentation: CGImage? { originalThumbnail }
        var editedThumbnailForPresentation: CGImage? { editedThumbnailImage }
        /// The final cell shape, independent of which pixels have arrived: live document geometry
        /// when one is installed, else the package summary's published presented ratio, else the
        /// source aspect. Publishing original or edited pixels never changes it.
        var libraryAspectRatio: Double {
            let sourceRatio: Double? = asset.dimensions.flatMap { dimensions in
                dimensions.width > 0 && dimensions.height > 0
                    ? Double(dimensions.width) / Double(dimensions.height) : nil
            }
            if hasLivePresentedGeometry, let sourceRatio {
                return LibraryGridLayout.presentedAspectRatio(
                    sourceAspectRatio: sourceRatio, crop: presentedCrop, rotation: presentedRotation
                )
            }
            if Self.isUsableRatio(asset.presentedAspectRatio), let published = asset.presentedAspectRatio {
                return LibraryGridLayout.normalizedAspectRatio(published)
            }
            guard let sourceRatio else { return 4.0 / 3.0 }
            return LibraryGridLayout.presentedAspectRatio(
                sourceAspectRatio: sourceRatio, crop: presentedCrop, rotation: presentedRotation
            )
        }

        private static func isUsableRatio(_ ratio: Double?) -> Bool {
            guard let ratio else { return false }
            return ratio.isFinite && ratio > 0
        }

        init(
            asset: PhotoAsset, thumbnail: CGImage? = nil,
            metadata: ImageMetadata? = nil, subfolder: String = ""
        ) {
            self.asset = asset
            self.displayedThumbnail = thumbnail
            self.originalThumbnail = thumbnail
            self.metadata = metadata
            self.subfolder = subfolder
        }

        convenience init(
            url: URL?, displayName: String, thumbnail: CGImage? = nil,
            imageData: Data?, metadata: ImageMetadata? = nil, subfolder: String = ""
        ) {
            if let url {
                self.init(
                    asset: PhotoAsset(url: url, filename: displayName), thumbnail: thumbnail,
                    metadata: metadata, subfolder: subfolder
                )
            } else if let imageData {
                self.init(
                    asset: PhotoAsset(data: imageData, filename: displayName), thumbnail: thumbnail,
                    metadata: metadata, subfolder: subfolder
                )
            } else {
                preconditionFailure("An image item needs either a URL or image data")
            }
        }

        @MainActor func setOriginalThumbnail(_ thumbnail: CGImage?) {
            originalThumbnail = thumbnail
            // A displayed edited raster — current or stale — is never replaced by the original.
            if editedThumbnailImage == nil || editedThumbnailUsesFallback {
                assignThumbnail(thumbnail, source: .thumbnail)
            }
        }

        /// Drop every decoded raster so an item outside the working set keeps only identity and
        /// metadata. The edit revision and stored-frame tag go with the pixels they described, so a
        /// revisit hydrates from the durable frame instead of trusting pixels that are gone.
        @MainActor func releaseDecodedThumbnails() {
            displayedThumbnail = nil
            originalThumbnail = nil
            editedThumbnailImage = nil
            editedThumbnailUsesFallback = false
            storedEditedFrameMetadata = nil
            editedThumbnailRevision = nil
            pendingThumbnailSource = nil
            asset.thumbnailState = .notRequested
        }

        /// Take over the pixels of the cell this item replaces in a window reload, so a photo on
        /// screen does not return to the placeholder while it is decoded again. The edit revision,
        /// stored-frame tag and live geometry describe those pixels, so they move with them.
        /// Ignored when the source behind the id has changed.
        @MainActor func adoptPresentedPixels(from previous: Item) {
            guard previous.thumbnail != nil,
                  previous.asset.source.portableIdentity == asset.source.portableIdentity
            else { return }
            displayedThumbnail = previous.displayedThumbnail
            originalThumbnail = previous.originalThumbnail
            editedThumbnailImage = previous.editedThumbnailImage
            editedThumbnailUsesFallback = previous.editedThumbnailUsesFallback
            storedEditedFrameMetadata = previous.storedEditedFrameMetadata
            editedThumbnailRevision = previous.editedThumbnailRevision
            presentedCrop = previous.presentedCrop
            presentedRotation = previous.presentedRotation
            hasLivePresentedGeometry = previous.hasLivePresentedGeometry
            asset.thumbnailState = .ready
        }

        /// Open Image… historically presents selected files without their extensions. Keep that
        /// presentation-only convention separate from the package's durable source filename.
        func setDisplayNameOverride(_ name: String?) {
            displayNameOverride = name
        }

        @MainActor func applyEditedThumbnail(_ thumbnail: CGImage?, revision: String) {
            let replacesStoredFrame = storedEditedFrameMetadata != nil && thumbnail != nil
            editedThumbnailRevision = revision
            editedThumbnailUsesFallback = thumbnail == nil
            editedThumbnailImage = thumbnail
            storedEditedFrameMetadata = nil
            assignThumbnail(
                thumbnail ?? originalThumbnail,
                source: thumbnail == nil ? .thumbnail : (replacesStoredFrame ? .refinement : .settled)
            )
        }

        /// Keep the displayed raster while marking its edit revision as stale. A replacement can
        /// then be admitted without treating the retained pixels as a match for the new document.
        func markEditedThumbnailStale() {
            editedThumbnailRevision = nil
        }

        /// Confirm a persisted raster already on screen without assigning its pixels a second time.
        /// The frame metadata ties the confirmation to the specific stored raster, even when an
        /// older edit was displayed before this request began.
        @discardableResult
        func confirmStoredEditedThumbnail(
            revision: String, metadata: PresentationFrameMetadata
        ) -> Bool {
            guard storedEditedFrameMetadata == metadata, editedThumbnailImage != nil else {
                return false
            }
            editedThumbnailRevision = revision
            editedThumbnailUsesFallback = false
            return true
        }

        /// Show a persisted edited frame while the current edit is being confirmed. It carries no
        /// revision, so the edited-thumbnail coordinator still classifies it and refines it once if
        /// it is stale. Ignored when edited pixels are already displayed.
        @discardableResult
        @MainActor func applyStoredEditedThumbnail(
            _ thumbnail: CGImage, metadata: PresentationFrameMetadata
        ) -> Bool {
            guard editedThumbnailImage == nil else { return false }
            editedThumbnailUsesFallback = false
            editedThumbnailImage = thumbnail
            storedEditedFrameMetadata = metadata
            assignThumbnail(thumbnail, source: .stored)
            return true
        }

        @MainActor private func assignThumbnail(
            _ thumbnail: CGImage?, source: PresentationRasterSource
        ) {
            pendingThumbnailSource = source
            self.thumbnail = thumbnail
            pendingThumbnailSource = nil
        }

        @MainActor @inline(__always)
        private func recordThumbnailAssignmentIfNeeded(source: PresentationRasterSource) {
            guard let ledger = presentationChangeLedger else { return }
            ledger.recordRasterAssignment(on: .gridCell(id), source: source)
            ledger.recordRasterAssignment(on: .filmstripCell(id), source: source)
        }

        /// Adopt the geometry a persisted frame was presented with, for a package whose summary has
        /// no published ratio. Never overrides live document geometry or a published ratio.
        @discardableResult
        @MainActor func adoptStoredGeometry(_ geometry: PresentedGeometry) -> Bool {
            guard !hasLivePresentedGeometry,
                  !Self.isUsableRatio(asset.presentedAspectRatio),
                  let dimensions = asset.dimensions, dimensions.width > 0, dimensions.height > 0
            else { return false }
            let before = libraryAspectRatio
            presentedCrop = geometry.crop
            presentedRotation = geometry.rotation
            let after = libraryAspectRatio
            recordCellGeometryReflow(from: before, to: after)
            return abs(after - before) > 1e-9
        }

        /// Adopt the oriented aspect ratio a persisted *original* thumbnail was made with, for a
        /// photo whose cell shape is still the 4:3 placeholder: the package stores no pixel
        /// dimensions, so an unedited photo otherwise reflows when its metadata arrives. Never
        /// overrides dimensions, a published ratio, or live document geometry.
        @discardableResult
        @MainActor func adoptStoredOriginalAspect(_ geometry: PresentedGeometry) -> Bool {
            guard !hasLivePresentedGeometry, !hasResolvedLibraryAspect,
                  Self.isUsableRatio(geometry.orientedAspectRatio) else { return false }
            let before = libraryAspectRatio
            asset.presentedAspectRatio = LibraryGridLayout.normalizedAspectRatio(
                geometry.orientedAspectRatio
            )
            let after = libraryAspectRatio
            recordCellGeometryReflow(from: before, to: after)
            return abs(after - before) > 1e-9
        }

        /// Install the document's crop and rotation. Returns true only when the cell shape changes,
        /// so a document that agrees with the published ratio causes no relayout.
        @discardableResult
        @MainActor func setPresentedCrop(
            _ crop: CropAdjustments, rotation: ImageRotation
        ) -> Bool {
            let before = libraryAspectRatio
            presentedCrop = crop
            presentedRotation = rotation
            hasLivePresentedGeometry = true
            let after = libraryAspectRatio
            recordCellGeometryReflow(from: before, to: after)
            return abs(after - before) > 1e-9
        }

        /// Apply a package repair's narrow geometry update without replacing the asset snapshot,
        /// restarting thumbnail work, or overriding a live document already installed in Edit.
        @discardableResult
        @MainActor func adoptPublishedPresentedAspectRatio(_ ratio: Double) -> Bool {
            guard ratio.isFinite, ratio > 0 else { return false }
            let before = libraryAspectRatio
            asset.presentedAspectRatio = LibraryGridLayout.normalizedAspectRatio(ratio)
            let after = libraryAspectRatio
            recordCellGeometryReflow(from: before, to: after)
            return abs(after - before) > 1e-9
        }

        func markLibraryLayoutPresented() {
            hasAppearedInLibraryGrid = true
        }

        @MainActor private func recordCellGeometryReflow(from before: Double, to after: Double) {
            guard hasAppearedInLibraryGrid, abs(after - before) > 1e-9 else { return }
            recordCellGeometryIfNeeded(from: before, to: after)
            KromoraObservability.event(
                .cellGeometryReflow,
                detail: "previous_ratio=\(before) next_ratio=\(after)"
            )
        }

        @MainActor @inline(__always)
        private func recordCellGeometryIfNeeded(from before: Double, to after: Double) {
            guard let ledger = presentationChangeLedger else { return }
            let oldRatio = String(format: "%.6f", before)
            let newRatio = String(format: "%.6f", after)
            ledger.recordGeometryChange(on: .gridCell(id), from: oldRatio, to: newRatio)
            ledger.recordGeometryChange(on: .filmstripCell(id), from: oldRatio, to: newRatio)
        }
    }

    struct ScanWarning: Identifiable, Equatable, Sendable {
        let id: String
        let message: String
    }

    var items: [Item] = []
    var selectedIndex = 0
    private(set) var selection = LibrarySelectionModel()
    var isActive = false
    var isScanning = false
    private(set) var scanWarnings: [ScanWarning] = []
    private(set) var filter = LibraryFilter.all
    private(set) var portableTotalCount: Int?
    private(set) var portablePageIndex = 0
    private(set) var portablePageSize = 500
    private(set) var portableQuery = LibraryQuery.all
    private(set) var cropGeneration = 0
    private(set) var storedGeometryFallbackReflowCount = 0

    var onThumbnailDemand: (@MainActor @Sendable (PhotoAssetID, ImageWorkScheduler.Priority) -> Void)?

    /// The package's persisted thumbnail frames. Nil for collections that are not package-backed
    /// (and most unit tests); thumbnails then decode from source exactly as before.
    var thumbnailFrameStore: ThumbnailFrameStore?
    /// Column count of the mounted Library grid, published by the view so Up/Down can step by
    /// rows. Not observed: it changes with window width and nothing renders from it.
    @ObservationIgnored var libraryGridColumns = 1
    /// id → index lookup. Hits are verified against `items`, so a mutation never needs to
    /// invalidate it; a miss rebuilds it once.
    @ObservationIgnored private var itemIndexCache: [PhotoAssetID: Int] = [:]
    var onVisibleIDsPublished: (@MainActor @Sendable ([PhotoAssetID]) -> Void)?
    private var frameReadJobIDs: Set<ImageWorkScheduler.JobID> = []
    private var pendingFrameReadIDs: Set<PhotoAssetID> = []
    private var completedFrameReadIDs: Set<PhotoAssetID> = []
    private var frameReadWindowIDs: Set<PhotoAssetID> = []
    private var frameReadWaiters: [CheckedContinuation<Void, Never>] = []

    private var collectionRevision: UInt64 = 0
    @ObservationIgnored private var presentationChangeLedger: PresentationChangeLedger?
    private var filterRevision: UInt64 = 0
    private let projectionCache = CollectionProjection.Cache()
    private struct CullingChange {
        let itemID: PhotoAssetID
        let oldState: PhotoAssetLibraryState
        let activeIDBefore: PhotoAssetID?
    }
    /// The pre-change rating and flag of a selected photo that had no loaded row.
    struct UnloadedCullingChange: Sendable, Equatable {
        let assetID: PortablePhotoAssetID
        let rating: Int
        let flag: PhotoFlag
    }
    private struct CullingGroup {
        var changes: [CullingChange]
        var unloaded: [UnloadedCullingChange] = []
    }
    /// One entry per user action: a batch over a multi-selection undoes together, including
    /// selected photos outside the loaded window.
    private var cullingUndoStack: [CullingGroup] = []
    /// Unloaded photos the last undo restored; the owner writes them through the catalog.
    private(set) var lastUndoneUnloadedChanges: [UnloadedCullingChange] = []
    private(set) var lastCullingAssetID: PhotoAssetID?
    /// Every photo the last culling action changed, for catalog persistence.
    private(set) var lastCullingAssetIDs: [PhotoAssetID] = []
    private let scheduler: ImageWorkScheduler
    let frameLookupLedger: FrameLookupLedger
    private let originalThumbnailProvider: OriginalThumbnailProvider
    private var thumbnailJobIDs: Set<ImageWorkScheduler.JobID> = []
    private var thumbnailGeneration: UInt64 = 0
    private var isThumbnailDemandDriven = false
    private var thumbnailDemandIDs: Set<PhotoAssetID> = []
    private var thumbnailDemandPriorities: [PhotoAssetID: ImageWorkScheduler.Priority] = [:]
    private var preparedThumbnailIDs: Set<PhotoAssetID> = []
    /// Photos whose edited thumbnails the visible window asked for. Originals are queued
    /// only after packed-frame reads; edited renders then follow the original fallback.
    private var visibleEditedThumbnailIDs: [PhotoAssetID] = []
    private var visibleEditedDemandScheduled = false
    private var visibleEditedDemandGeneration: UInt64 = 0
    /// True while a refill of the visible edited demand is queued for the next main-actor turn.
    @ObservationIgnored private var visibleEditedRefillPending = false

    /// IDs whose edited thumbnails are currently requested by the visible grid or filmstrip.
    /// Scan-driven Look refreshes use this to avoid rebuilding thumbnails that have scrolled away.
    var visibleEditedThumbnailAssetIDs: Set<PhotoAssetID> {
        Set(visibleEditedThumbnailIDs)
    }
    private var metadataTask: Task<Void, Never>?
    private var metadataContinuation: AsyncStream<MetadataRequest>.Continuation?
    private var nextMetadataRequestID: UInt64 = 0
    private var pendingMetadataRequestIDs: Set<UInt64> = []
    private var metadataCompletionWaiters: [CheckedContinuation<Void, Never>] = []
    private var scanGeneration: UInt64 = 0

    private struct MetadataRequest: Sendable {
        let id: UInt64
        let itemID: PhotoAssetID
        let generation: UInt64
        let name: String
        let source: ImageSource.Backing
    }
    private enum MetadataOutcome: Sendable {
        case success(ImageMetadata)
        case failure(String)
    }

    init(
        scheduler: ImageWorkScheduler = ImageWorkScheduler(),
        frameLookupLedger: FrameLookupLedger = .shared,
        originalThumbnailProvider: @escaping OriginalThumbnailProvider = { url, data, fingerprint, identity, store, ledger, surface in
            await OriginalThumbnailLoader.load(
                url: url, data: data, dataFingerprint: fingerprint,
                identity: identity, store: store, ledger: ledger, surface: surface
            )
        }
    ) {
        self.scheduler = scheduler
        self.frameLookupLedger = frameLookupLedger
        self.originalThumbnailProvider = originalThumbnailProvider
    }

    // Teardown that needs the main actor belongs in `shutdown()`. `deinit` is nonisolated
    // and must not touch MainActor-isolated state (Swift 6 zero-opt-out policy).

    var selectedItem: Item? {
        guard isActive, let activeID = selection.activeID else { return nil }
        return items.first { $0.id == activeID }
    }
    var scanToken: UInt64 { scanGeneration }
    var selectedIndices: [Int] { CollectionProjection.selectedIndices(items: items, selection: selection) }
    var selectedItems: [Item] { selectedIndices.map { items[$0] } }

    var deletionCandidates: [DeletionCandidate] {
        let ids = selection.selectedIDs.isEmpty
            ? (selection.activeID.map { Set([$0]) } ?? []) : selection.selectedIDs
        // An empty selection must not walk `items`. Each item's id/name reads its observable
        // asset, and a view that only needed `.isEmpty` would subscribe to every photo and
        // keep the library update from finishing.
        guard !ids.isEmpty else { return [] }
        return items.filter { ids.contains($0.id) }.map {
            DeletionCandidate(
                id: $0.id, displayName: $0.displayName, url: $0.url, sourceKind: .managed,
                portableIdentity: $0.asset.source.portableIdentity)
        }
    }

    func sourceKind(for item: Item) -> LibrarySourceKind { .managed }
    var filteredItems: [Item] { collectionProjection.filteredIndices.map { items[$0] } }
    var filteredIndices: [Int] { collectionProjection.filteredIndices }
    var filteredItemCount: Int { filteredIndices.count }
    var projectionRebuildCount: Int { projectionCache.rebuildCount }

    func setFilter(_ filter: LibraryFilter) {
        guard self.filter != filter else { return }
        self.filter = filter
        filterRevision &+= 1
        reconcileFilteredSelection()
    }
    func clearFilter() { setFilter(.all) }

    /// The photos a culling key acts on: every selected photo (Shift/Command selection in the
    /// grid or the filmstrip), or the active photo when nothing else is selected.
    var cullingTargetIDs: [PhotoAssetID] {
        let selected = selection.orderedIDs(from: items.map(\.id))
        if selected.count > 1 || hasBatchSelection { return selected }
        return selectedItem.map { [$0.id] } ?? []
    }

    /// True when the authoritative selection holds more than one photo, whether or not their
    /// rows are loaded. A package-backed Select All can select photos outside the loaded window.
    var hasBatchSelection: Bool { selection.selectedIDs.count > 1 }

    /// Selected package ids that have no row in the loaded window. Empty without a package window.
    var unloadedSelectedPortableIDs: [PortablePhotoAssetID] {
        guard isPortableWindowed else { return [] }
        let loaded = Set(items.map(\.id))
        return selection.selectedIDs.subtracting(loaded).compactMap { Self.portableID(for: $0) }
    }

    /// Flag the whole selection. A single photo keeps the one-photo behavior, including advancing
    /// to the next photo; a batch stays on its selection so the next key still applies to it.
    @discardableResult
    func setFlagForSelection(_ flag: PhotoFlag, advance shouldAdvance: Bool = false) -> Bool {
        guard hasBatchSelection || cullingTargetIDs.count > 1 else {
            return setFlag(flag, advance: shouldAdvance)
        }
        let ids = cullingTargetIDs
        var group: [CullingChange] = []
        for id in ids {
            guard let index = itemIndex(for: id), items[index].asset.flag != flag else { continue }
            group.append(.init(
                itemID: id, oldState: items[index].asset.libraryState,
                activeIDBefore: selection.activeID
            ))
            items[index].asset.flag = flag
        }
        return finishCullingBatch(group)
    }

    /// Rate the whole selection (see `setFlagForSelection`).
    @discardableResult
    func setRatingForSelection(_ rating: Int) -> Bool {
        guard hasBatchSelection || cullingTargetIDs.count > 1 else { return setRating(rating) }
        let ids = cullingTargetIDs
        let clamped = min(max(rating, 0), 5)
        var group: [CullingChange] = []
        for id in ids {
            guard let index = itemIndex(for: id), items[index].asset.rating != clamped else { continue }
            group.append(.init(
                itemID: id, oldState: items[index].asset.libraryState,
                activeIDBefore: selection.activeID
            ))
            items[index].asset.rating = clamped
        }
        return finishCullingBatch(group)
    }

    /// Attach the old state of unloaded photos changed by the culling action that just ran, so
    /// the same undo step restores them. Joins the action's group when loaded rows changed too.
    func recordUnloadedCullingChanges(_ changes: [UnloadedCullingChange], joiningLoadedChange: Bool) {
        guard !changes.isEmpty else { return }
        if joiningLoadedChange, !cullingUndoStack.isEmpty {
            cullingUndoStack[cullingUndoStack.count - 1].unloaded += changes
        } else {
            pushCullingGroup(CullingGroup(changes: [], unloaded: changes))
        }
    }

    private func finishCullingBatch(_ group: [CullingChange]) -> Bool {
        guard !group.isEmpty else { return false }
        pushCullingGroup(CullingGroup(changes: group))
        lastCullingAssetIDs = group.map(\.itemID)
        lastCullingAssetID = group.last?.itemID
        invalidateCollectionProjection(notify: true)
        if !filteredIndices.contains(selectedIndex) { reconcileFilteredSelection() }
        return true
    }

    @discardableResult
    func setFlag(
        _ flag: PhotoFlag, for id: PhotoAssetID? = nil, advance shouldAdvance: Bool = false
    ) -> Bool {
        guard let itemID = id ?? selectedItem?.id,
              let index = itemIndex(for: itemID) else { return false }
        let oldState = items[index].asset.libraryState
        guard oldState.flag != flag else {
            if shouldAdvance { advance(from: index) }
            return false
        }
        recordCullingChange(itemID: itemID, oldState: oldState)
        lastCullingAssetID = itemID
        lastCullingAssetIDs = [itemID]
        items[index].asset.flag = flag
        invalidateCollectionProjection(notify: true)
        if shouldAdvance { advance(from: index) }
        if !filteredIndices.contains(selectedIndex) { reconcileFilteredSelection() }
        return true
    }

    @discardableResult
    func setRating(_ rating: Int, for id: PhotoAssetID? = nil) -> Bool {
        guard let itemID = id ?? selectedItem?.id,
              let index = itemIndex(for: itemID) else { return false }
        let clamped = min(max(rating, 0), 5)
        let oldState = items[index].asset.libraryState
        guard oldState.rating != clamped else { return false }
        recordCullingChange(itemID: itemID, oldState: oldState)
        lastCullingAssetID = itemID
        lastCullingAssetIDs = [itemID]
        items[index].asset.rating = clamped
        invalidateCollectionProjection(notify: true)
        if !filteredIndices.contains(selectedIndex) { reconcileFilteredSelection() }
        return true
    }

    @discardableResult
    func undoLastCullingChange() -> Bool {
        lastUndoneUnloadedChanges = []
        guard let entry = cullingUndoStack.popLast() else { return false }
        let group = entry.changes
        lastUndoneUnloadedChanges = entry.unloaded
        var restored: [PhotoAssetID] = []
        for change in group {
            guard let index = items.firstIndex(where: { $0.id == change.itemID }) else {
                if let assetID = Self.portableID(for: change.itemID) {
                    lastUndoneUnloadedChanges.append(.init(
                        assetID: assetID,
                        rating: change.oldState.rating,
                        flag: change.oldState.flag
                    ))
                }
                continue
            }
            items[index].asset.libraryState = change.oldState
            restored.append(change.itemID)
        }
        guard let first = group.first, !restored.isEmpty else {
            lastCullingAssetIDs = []
            return !lastUndoneUnloadedChanges.isEmpty
        }
        lastCullingAssetIDs = restored
        lastCullingAssetID = restored.last
        invalidateCollectionProjection(notify: true)
        // A batch keeps its selection so the user can keep working on it; a single change puts
        // focus back where it was.
        if group.count == 1, let activeID = first.activeIDBefore,
           filteredIndices.contains(where: { items[$0].id == activeID }) {
            var next = selection
            next.focus(activeID, in: items.map(\.id))
            selection = next
            syncSelectedIndex()
        } else { reconcileFilteredSelection() }
        return true
    }

    func loadPortableAssets(_ assets: [PhotoAsset]) {
        loadPortableWindow(assets: assets, totalCount: assets.count, pageIndex: 0,
                           pageSize: max(1, assets.count), query: .all)
    }

    func loadPortableWindow(
        assets: [PhotoAsset], totalCount: Int, pageIndex: Int,
        pageSize: Int, query: LibraryQuery
    ) {
        scanGeneration &+= 1
        // Cells keep their identity across a reload, so SwiftUI never re-fires `onAppear`; carry
        // the demand over for ids that survive instead of leaving those cells on a spinner.
        // Prepared neighbors alone are speculative, but an explicit cell request can overlap
        // that set. Preserve actual demand rather than excluding every prepared neighbor.
        let priorDemand = thumbnailDemandPriorities.filter { thumbnailDemandIDs.contains($0.key) }
        let priorVisible = visibleEditedThumbnailIDs
        // Only cells with restored demand keep pixels; anything else would have no release path.
        let onScreen = Set(priorVisible).union(priorDemand.keys)
        let priorItems = Dictionary(
            items.filter { onScreen.contains($0.id) }.map { ($0.id, $0) },
            uniquingKeysWith: { first, _ in first })
        cancelThumbnailWork()
        stopMetadataLoading()
        items = assets.map { asset in
            let item = Item(asset: asset)
            if let previous = priorItems[asset.id] { item.adoptPresentedPixels(from: previous) }
            return item
        }
        if let presentationChangeLedger {
            items.forEach { $0.presentationChangeLedger = presentationChangeLedger }
        }
        selectedIndex = 0
        selection.clear()
        portableTotalCount = totalCount
        portablePageIndex = max(0, pageIndex)
        portablePageSize = max(1, pageSize)
        portableQuery = query
        scanWarnings = []
        isScanning = false
        isActive = !items.isEmpty
        invalidateCollectionProjection()
        startMetadataLoading()
        for item in items { enqueueMetadata(for: item, generation: scanGeneration) }
        enqueueThumbnails()
        restoreThumbnailDemand(priorities: priorDemand, visible: priorVisible)
    }

    /// Incrementally fold newly committed assets into the loaded window. `orderedIDs` is the full
    /// query order of the loaded pages; existing cells (with their thumbnails, demand, and
    /// selection) are reused, so nothing is cancelled or reset and scroll position is unaffected.
    /// Cells pushed past the loaded pages by an earlier insertion are dropped and fault back in
    /// through the normal next-page path.
    func mergePortableWindow(
        orderedIDs: [PhotoAssetID], newAssets: [PhotoAsset], totalCount: Int
    ) {
        guard portableTotalCount != nil else { return }
        var byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var fresh: [Item] = []
        for asset in newAssets where byID[asset.id] == nil {
            let item = Item(asset: asset)
            if let presentationChangeLedger { item.presentationChangeLedger = presentationChangeLedger }
            // An arriving photo shows the cell spinner until its thumbnail lands.
            item.asset.thumbnailState = .loading
            byID[asset.id] = item
            fresh.append(item)
        }
        let merged = orderedIDs.compactMap { byID[$0] }
        let retained = Set(merged.map(\.id))
        for item in items where !retained.contains(item.id) {
            let jobID = thumbnailJobID(for: item)
            scheduler.cancel(id: jobID)
            thumbnailJobIDs.remove(jobID)
            thumbnailDemandIDs.remove(item.id)
            thumbnailDemandPriorities.removeValue(forKey: item.id)
            preparedThumbnailIDs.remove(item.id)
        }
        items = merged
        portableTotalCount = totalCount
        isActive = !items.isEmpty
        invalidateCollectionProjection()
        syncSelectedIndex()
        for item in fresh { enqueueMetadata(for: item, generation: scanGeneration) }
        enqueueThumbnails()
    }

    private func restoreThumbnailDemand(
        priorities: [PhotoAssetID: ImageWorkScheduler.Priority], visible: [PhotoAssetID]
    ) {
        guard isThumbnailDemandDriven else { return }
        let present = Set(items.map(\.id))
        let survivingVisible = visible.filter { present.contains($0) }
        if !survivingVisible.isEmpty { requestVisibleThumbnails(for: survivingVisible) }
        let visibleSet = Set(survivingVisible)
        for (id, priority) in priorities where present.contains(id) && !visibleSet.contains(id) {
            requestThumbnail(for: id, priority: priority)
        }
    }

    @discardableResult
    func appendPortableWindow(assets: [PhotoAsset], pageIndex: Int) -> Bool {
        guard portableTotalCount != nil, pageIndex == portablePageIndex + 1, !assets.isEmpty else {
            return false
        }
        let existing = Set(items.map(\.id))
        let fresh = assets.filter { !existing.contains($0.id) }.map { Item(asset: $0) }
        items.append(contentsOf: fresh)
        portablePageIndex = pageIndex
        invalidateCollectionProjection()
        for item in fresh { enqueueMetadata(for: item, generation: scanGeneration) }
        enqueueThumbnails()
        return true
    }

    /// O(1) amortized replacement for `items.firstIndex(where:)`, which a thousands-item library
    /// otherwise pays on every thumbnail arrival, request, and release.
    func itemIndex(for id: PhotoAssetID) -> Int? {
        if let cached = itemIndexCache[id], items.indices.contains(cached), items[cached].id == id {
            return cached
        }
        var rebuilt: [PhotoAssetID: Int] = [:]
        rebuilt.reserveCapacity(items.count)
        for (index, item) in items.enumerated() { rebuilt[item.id] = index }
        itemIndexCache = rebuilt
        return rebuilt[id]
    }

    var isPortableWindowed: Bool { portableTotalCount != nil }
    var portableHasMorePages: Bool {
        guard let total = portableTotalCount else { return false }
        return (portablePageIndex + 1) * portablePageSize < total
    }

    func syncPortableSelection(
        selectedIDs: Set<PortablePhotoAssetID>, activeID: PortablePhotoAssetID?
    ) {
        guard portableTotalCount != nil else { return }
        // The authority owns the full id set. Loaded rows come first in display order; ids whose
        // rows are not loaded stay selected (no item or thumbnail is needed to hold them).
        let loaded = items.compactMap { item -> PhotoAssetID? in
            guard let id = Self.portableID(for: item.id), selectedIDs.contains(id) else { return nil }
            return item.id
        }
        let loadedSet = Set(loaded)
        let unloaded = selectedIDs.map(Self.photoID(for:)).filter { !loadedSet.contains($0) }
        let loadedActive = activeID.map(Self.photoID(for:)).flatMap { id in
            items.contains(where: { $0.id == id }) ? id : nil
        }
        var next = selection
        next.adopt(loaded + unloaded, active: loadedActive ?? loaded.last)
        if let loadedActive {
            selectedIndex = items.firstIndex(where: { $0.id == loadedActive }) ?? selectedIndex
        }
        selection = next
    }

    /// Ids of the whole selection, including photos whose rows are not loaded.
    var selectedAssetIDs: [PhotoAssetID] {
        let loaded = selection.orderedIDs(from: items.map(\.id))
        let loadedSet = Set(loaded)
        return loaded + selection.selectedIDs.filter { !loadedSet.contains($0) }
    }

    func refresh() { /* Package refreshes are explicit session/index reloads. */ }
    func scanCompletion() async {
        guard !pendingMetadataRequestIDs.isEmpty else { return }
        await withCheckedContinuation { continuation in
            metadataCompletionWaiters.append(continuation)
        }
    }

    func recordScanWarning(_ message: String) {
        guard !scanWarnings.contains(where: { $0.message == message }) else { return }
        scanWarnings.append(.init(id: message, message: message))
    }

    func shutdown() async {
        scanGeneration &+= 1
        cancelThumbnailWork()
        let task = metadataTask
        stopMetadataLoading()
        await task?.value
        isScanning = false
    }

    @discardableResult
    func removeItems(with ids: Set<PhotoAssetID>) -> [DeletionCandidate] {
        let removed = items.filter { ids.contains($0.id) }.map {
            DeletionCandidate(id: $0.id, displayName: $0.displayName, url: $0.url, sourceKind: .managed)
        }
        guard !removed.isEmpty else { return [] }
        for item in items where ids.contains(item.id) {
            let jobID = thumbnailJobID(for: item)
            scheduler.cancel(id: jobID)
            thumbnailJobIDs.remove(jobID)
            thumbnailDemandIDs.remove(item.id)
            thumbnailDemandPriorities.removeValue(forKey: item.id)
            preparedThumbnailIDs.remove(item.id)
        }
        items.removeAll { ids.contains($0.id) }
        cullingUndoStack = cullingUndoStack.compactMap { group in
            var kept = group
            kept.changes = group.changes.filter { !ids.contains($0.itemID) }
            return kept.changes.isEmpty && kept.unloaded.isEmpty ? nil : kept
        }
        portableTotalCount = portableTotalCount.map { max(0, $0 - removed.count) }
        invalidateCollectionProjection()
        reconcileSelection()
        selectedIndex = min(selectedIndex, max(0, items.count - 1))
        isActive = !items.isEmpty
        return removed
    }

    var thumbnailEntries: [ThumbnailEntry] { collectionProjection.thumbnailEntries }
    func resolvedItem(for entry: ThumbnailEntry) -> (index: Int, item: Item)? {
        guard let index = entry.itemIndex else { return nil }
        if items.indices.contains(index), items[index].id == entry.id { return (index, items[index]) }
        guard let current = items.firstIndex(where: { $0.id == entry.id }) else { return nil }
        return (current, items[current])
    }

    func beginThumbnailDemand() {
        guard !isThumbnailDemandDriven else { return }
        isThumbnailDemandDriven = true
        cancelThumbnailWork()
        // Admit packed reads for the selected/adjacent window first. Original decodes are queued
        // by `fillThumbnailQueue` only after those reads resolve.
        prepareAdjacentThumbnails(around: selectedIndex, requestsEditedThumbnails: false)
        fillThumbnailQueue()
    }

    func requestThumbnail(
        for id: PhotoAssetID,
        priority: ImageWorkScheduler.Priority = .visibleGrid,
        requestsEditedThumbnail: Bool = true
    ) {
        guard isThumbnailDemandDriven, let index = itemIndex(for: id) else { return }
        // Record the cell's demand even if a cached frame already painted it or its packed
        // read is still pending. A reload replaces that raster without another onAppear.
        thumbnailDemandIDs.insert(id)
        thumbnailDemandPriorities[id] = priority
        _ = admitFrameReads(visible: [id], indexByID: [id: index], prefetch: false)
        if pendingFrameReadIDs.contains(id) {
            let generation = thumbnailGeneration
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.waitForFrameReads(of: [id])
                guard generation == self.thumbnailGeneration,
                      self.thumbnailDemandIDs.contains(id),
                      let currentIndex = self.itemIndex(for: id) else { return }
                self.requestOriginalThumbnail(for: id, at: currentIndex, priority: priority)
                if requestsEditedThumbnail { self.onThumbnailDemand?(id, priority) }
            }
        } else {
            requestOriginalThumbnail(for: id, at: index, priority: priority)
            if requestsEditedThumbnail { onThumbnailDemand?(id, priority) }
        }
    }

    /// Admit fast previews for the photos in the viewport, then their edited renders.
    ///
    /// Edited work is one turn behind the originals and uses background priority, so a free
    /// thumbnail slot keeps painting embedded previews until that window is queued. Calling
    /// this for the visible grid cells is what fills the grid without waiting for a click.
    func requestVisibleThumbnails(for ids: [PhotoAssetID]) {
        guard !ids.isEmpty else { return }
        if !isThumbnailDemandDriven { beginThumbnailDemand() }
        let previousFrameReadWindowIDs = frameReadWindowIDs
        var indexByID: [PhotoAssetID: Int] = [:]
        indexByID.reserveCapacity(ids.count)
        var admitted: [PhotoAssetID] = []
        admitted.reserveCapacity(ids.count)
        for id in ids {
            guard let index = itemIndex(for: id) else { continue }
            indexByID[id] = index
            admitted.append(id)
        }
        visibleEditedThumbnailIDs = admitted
        onVisibleIDsPublished?(admitted)
        // Persisted frames are read for the whole window before any source decode or edited
        // render is admitted; both of those then find most of the window already painted.
        frameReadWindowIDs = Set(admitFrameReads(
            visible: admitted, indexByID: indexByID, prefetch: true
        ))
        evictThumbnailsOutsideWorkingSet(previousFrameReadWindowIDs.subtracting(frameReadWindowIDs))
        scheduleVisibleEditedThumbnails()
    }

    func releaseThumbnail(for id: PhotoAssetID) {
        guard isThumbnailDemandDriven else { return }
        thumbnailDemandIDs.remove(id)
        thumbnailDemandPriorities.removeValue(forKey: id)
        visibleEditedThumbnailIDs.removeAll { $0 == id }
        guard !isThumbnailInWorkingSet(id), let index = itemIndex(for: id) else { return }
        evictDecodedThumbnails(for: id, item: items[index])
    }

    private func evictThumbnailsOutsideWorkingSet(_ ids: Set<PhotoAssetID>) {
        for id in ids where !isThumbnailInWorkingSet(id) {
            guard let index = itemIndex(for: id) else { continue }
            evictDecodedThumbnails(for: id, item: items[index])
        }
    }

    private func evictDecodedThumbnails(for id: PhotoAssetID, item: Item) {
        let jobID = thumbnailJobID(for: item)
        scheduler.cancel(id: jobID)
        thumbnailJobIDs.remove(jobID)
        let frameReadID = ImageWorkScheduler.JobID("frame-read:\(id.raw)")
        if frameReadJobIDs.remove(frameReadID) != nil {
            scheduler.cancel(id: frameReadID)
        }
        pendingFrameReadIDs.remove(id)
        completedFrameReadIDs.remove(id)
        resumeFrameReadWaiters()
        // A decoded item outside the visible window and navigation neighborhood gives its pixels
        // back. The packed frame stays on disk, so forgetting that it was read lets a revisit
        // hydrate it again without a new render.
        item.releaseDecodedThumbnails()
    }

    private func isThumbnailInWorkingSet(_ id: PhotoAssetID) -> Bool {
        thumbnailDemandIDs.contains(id)
            || preparedThumbnailIDs.contains(id)
            || visibleEditedThumbnailIDs.contains(id)
            || frameReadWindowIDs.contains(id)
    }

    func selectAll() {
        var next = selection
        next.selectAll(in: filteredItems.map(\.id))
        selection = next
        syncSelectedIndex()
        prepareAdjacentThumbnails(around: selectedIndex)
        reprioritizeThumbnails()
    }

    func select(at index: Int, modifiers: LibrarySelectionModel.Modifiers = []) {
        guard isActive, items.indices.contains(index),
              filter.matches(flag: items[index].asset.flag, rating: items[index].asset.rating) else { return }
        var next = selection
        // Only range selection needs the whole ordering. The guard already established that
        // this item is visible; ordinary and Command clicks should not map the entire library.
        let orderedIDs = modifiers.contains(.shift) ? filteredItems.map(\.id) : [items[index].id]
        next.click(items[index].id, in: orderedIDs, modifiers: modifiers)
        selection = next
        syncSelectedIndex()
        prepareAdjacentThumbnails(around: selectedIndex)
        reprioritizeThumbnails()
    }

    func select(at index: Int) { select(at: index, modifiers: []) }

    /// Restores a whole selection value, reconciled against the currently filtered items so
    /// a restored snapshot can never select a photo the view no longer shows. This is the
    /// non-windowed half of selection cancellation (the mobile selection mode); the
    /// portable authority restores through the library session instead.
    func restoreSelection(_ snapshot: LibrarySelectionModel) {
        guard isActive else { return }
        var next = snapshot
        next.reconcile(with: filteredItems.map(\.id))
        selection = next
        syncSelectedIndex()
        prepareAdjacentThumbnails(around: selectedIndex)
        reprioritizeThumbnails()
    }
    func focus(id: PhotoAssetID) {
        guard isActive, items.contains(where: { $0.id == id }) else { return }
        var next = selection
        next.focus(id, in: filteredItems.map(\.id))
        selection = next
        syncSelectedIndex()
        prepareAdjacentThumbnails(around: selectedIndex)
        reprioritizeThumbnails()
    }
    func setSelection(at index: Int, additive: Bool = false) {
        select(at: index, modifiers: additive ? [.command] : [])
    }
    func selectNext() {
        guard let index = filteredIndices.first(where: { $0 > selectedIndex }) else { return }
        select(at: index)
    }
    func selectPrevious() {
        guard let index = filteredIndices.last(where: { $0 < selectedIndex }) else { return }
        select(at: index)
    }
    /// Whether stepping forward can reach another photo, including one on a page not loaded yet.
    var hasNextSelection: Bool {
        portableHasMorePages || filteredIndices.last.map { $0 > selectedIndex } == true
    }
    var hasPreviousSelection: Bool { filteredIndices.first.map { $0 < selectedIndex } == true }

    func clear() {
        scanGeneration &+= 1
        cancelThumbnailWork()
        stopMetadataLoading()
        items = []
        portableTotalCount = 0
        portablePageIndex = 0
        selection.clear()
        selectedIndex = 0
        invalidateCollectionProjection()
        isActive = false
        isScanning = false
    }

    func applyEditedThumbnail(_ thumbnail: CGImage?, for id: PhotoAssetID, revision: String) {
        guard let index = itemIndex(for: id) else { return }
        items[index].applyEditedThumbnail(thumbnail, revision: revision)
        // Reverting to the original falls back to the original raster. A cell that only ever
        // painted a stored edited frame never loaded one, and original loads are otherwise driven
        // by viewport demand, so request it here or the cell would spin indefinitely.
        if thumbnail == nil, items[index].thumbnail == nil {
            requestOriginalThumbnail(for: id, at: index, priority: priority(for: index))
        }
    }
    func applyStoredEditedThumbnail(
        _ thumbnail: CGImage, metadata: PresentationFrameMetadata, for id: PhotoAssetID
    ) {
        items.first { $0.id == id }?.applyStoredEditedThumbnail(thumbnail, metadata: metadata)
    }
    @discardableResult
    func confirmStoredEditedThumbnail(
        revision: String, metadata: PresentationFrameMetadata, for id: PhotoAssetID
    ) -> Bool {
        items.first { $0.id == id }?.confirmStoredEditedThumbnail(
            revision: revision, metadata: metadata
        ) ?? false
    }
    /// Called on every slider tick for the active photo, so it uses the cached index rather than a
    /// scan of the whole library.
    func setPresentedCrop(
        _ crop: CropAdjustments, rotation: ImageRotation = .zero, for id: PhotoAssetID
    ) {
        guard let index = itemIndex(for: id),
              items[index].setPresentedCrop(crop, rotation: rotation) else { return }
        cropGeneration += 1
        invalidateCollectionProjection(notify: true)
    }

    /// Patch only the package-published cell geometry. This invalidates the collection projection
    /// but never requeues reads or edited renders for the affected thumbnails.
    func applyPresentedAspectRatioUpdates(_ updates: [PortablePhotoAssetID: Double]) {
        var geometryChanged = false
        for (assetID, ratio) in updates {
            let photoID = Self.photoID(for: assetID)
            guard let item = items.first(where: { $0.id == photoID }) else { continue }
            geometryChanged = item.adoptPublishedPresentedAspectRatio(ratio) || geometryChanged
        }
        guard geometryChanged else { return }
        cropGeneration += 1
        invalidateCollectionProjection(notify: true)
    }

    private var collectionProjection: CollectionProjection.Snapshot {
        projectionCache.snapshot(
            items: items, filter: filter, collectionRevision: collectionRevision,
            filterRevision: filterRevision
        )
    }
    private func invalidateCollectionProjection(notify: Bool = false) {
        // `notify` is retained for call-site compatibility. Observation publishes the
        // revision bump automatically; no manual root notification is needed.
        _ = notify
        collectionRevision &+= 1
        recordCollectionProjectionInvalidationIfNeeded()
    }

    @inline(__always)
    private func recordCollectionProjectionInvalidationIfNeeded() {
        guard let ledger = presentationChangeLedger else { return }
        ledger.recordCollectionProjectionInvalidation()
    }

    func installPresentationChangeLedger(_ ledger: PresentationChangeLedger?) {
        presentationChangeLedger = ledger
        items.forEach { $0.presentationChangeLedger = ledger }
    }
    private func recordCullingChange(itemID: PhotoAssetID, oldState: PhotoAssetLibraryState) {
        pushCullingGroup(CullingGroup(changes: [
            .init(itemID: itemID, oldState: oldState, activeIDBefore: selection.activeID)
        ]))
    }
    private func pushCullingGroup(_ group: CullingGroup) {
        cullingUndoStack.append(group)
        if cullingUndoStack.count > 100 { cullingUndoStack.removeFirst() }
    }
    private func reconcileSelection() {
        var next = selection
        next.reconcile(with: items.map(\.id))
        if next.isEmpty, let first = items.first { next.click(first.id, in: items.map(\.id)) }
        selection = next
        syncSelectedIndex()
    }
    private func reconcileFilteredSelection() {
        guard let first = filteredIndices.first, !filteredIndices.contains(selectedIndex) else { return }
        var next = selection
        next.focus(items[first].id, in: items.map(\.id))
        selection = next
        syncSelectedIndex()
        reprioritizeThumbnails()
    }
    private func syncSelectedIndex() {
        guard let id = selection.activeID, let index = itemIndex(for: id) else {
            if items.isEmpty { selectedIndex = 0 }
            return
        }
        selectedIndex = index
    }
    private func advance(from index: Int) {
        if let next = filteredIndices.first(where: { $0 > index }) { select(at: next) }
    }
    private func stopMetadataLoading() {
        metadataContinuation?.finish()
        metadataContinuation = nil
        metadataTask?.cancel()
        metadataTask = nil
        pendingMetadataRequestIDs.removeAll()
        let waiters = metadataCompletionWaiters
        metadataCompletionWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
    private func startMetadataLoading() {
        let (stream, continuation) = AsyncStream<MetadataRequest>.makeStream()
        metadataContinuation = continuation
        metadataTask = Task.detached { [weak self] in
            for await request in stream {
                guard !Task.isCancelled else { return }
                let outcome = Self.readMetadata(request.source, name: request.name)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    self?.applyMetadata(
                        outcome, itemID: request.itemID, generation: request.generation,
                        requestID: request.id
                    )
                }
            }
        }
    }
    private func enqueueMetadata(for item: Item, generation: UInt64) {
        guard let source = item.url.map(ImageSource.Backing.url) ?? item.imageData.map(ImageSource.Backing.data) else { return }
        guard let metadataContinuation else { return }
        nextMetadataRequestID &+= 1
        let request = MetadataRequest(
            id: nextMetadataRequestID, itemID: item.id, generation: generation,
            name: item.displayName, source: source
        )
        pendingMetadataRequestIDs.insert(request.id)
        switch metadataContinuation.yield(request) {
        case .enqueued:
            break
        case .dropped, .terminated:
            pendingMetadataRequestIDs.remove(request.id)
            finishMetadataWaitersIfIdle()
        @unknown default:
            pendingMetadataRequestIDs.remove(request.id)
            finishMetadataWaitersIfIdle()
        }
    }
    private nonisolated static func readMetadata(_ source: ImageSource.Backing, name: String) -> MetadataOutcome {
        switch source {
        case .url(let url):
            guard let imageSource = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(imageSource) > 0 else {
                return .failure("Could not read metadata for \(name).")
            }
            return .success(ImageMetadata.read(from: url))
        case .data(let data):
            guard let imageSource = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(imageSource) > 0 else {
                return .failure("Could not read metadata for \(name).")
            }
            return .success(ImageMetadata.read(from: data))
        }
    }
    private func applyMetadata(
        _ outcome: MetadataOutcome, itemID: PhotoAssetID, generation: UInt64, requestID: UInt64
    ) {
        pendingMetadataRequestIDs.remove(requestID)
        guard generation == scanGeneration, let index = itemIndex(for: itemID) else {
            finishMetadataWaitersIfIdle()
            return
        }
        switch outcome {
        case .success(let metadata):
            items[index].metadata = metadata
            items[index].asset.updateMetadata(from: metadata)
        case .failure(let warning):
            if !scanWarnings.contains(where: { $0.message == warning }) {
                scanWarnings.append(.init(id: warning, message: warning))
            }
        }
        finishMetadataWaitersIfIdle()
    }
    private func finishMetadataWaitersIfIdle() {
        guard pendingMetadataRequestIDs.isEmpty else { return }
        let waiters = metadataCompletionWaiters
        metadataCompletionWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
    private func cancelThumbnailWork() {
        thumbnailGeneration &+= 1
        scheduler.cancel(ids: thumbnailJobIDs)
        thumbnailJobIDs.removeAll()
        scheduler.cancel(ids: frameReadJobIDs)
        frameReadJobIDs.removeAll()
        pendingFrameReadIDs.removeAll()
        completedFrameReadIDs.removeAll()
        frameReadWindowIDs.removeAll()
        thumbnailDemandIDs.removeAll()
        thumbnailDemandPriorities.removeAll()
        preparedThumbnailIDs.removeAll()
        visibleEditedThumbnailIDs.removeAll()
        visibleEditedDemandGeneration &+= 1
        visibleEditedDemandScheduled = false
        resumeFrameReadWaiters()
    }

    // MARK: Persisted frames

    /// Admit bounded, priority-ordered reads of the packed frames for a window: every visible photo
    /// plus one prefetch page of the photos that follow it. A photo already showing edited pixels
    /// needs nothing; rows that leave the tracked window can be read again on revisit.
    private func admitFrameReads(
        visible: [PhotoAssetID], indexByID: [PhotoAssetID: Int], prefetch: Bool
    ) -> [PhotoAssetID] {
        guard let store = thumbnailFrameStore, !visible.isEmpty else { return [] }
        var following: [PhotoAssetID] = []
        if prefetch, let last = visible.compactMap({ indexByID[$0] }).max() {
            let end = min(items.count, last + 1 + ThumbnailFrameReadPolicy.prefetchPageSize)
            if last + 1 < end { following = items[(last + 1)..<end].map(\.id) }
        }
        let window = ThumbnailFrameReadPolicy.window(visible: visible, following: following)
        let visibleSet = Set(visible)
        for id in window {
            guard !pendingFrameReadIDs.contains(id), !completedFrameReadIDs.contains(id),
                  let index = indexByID[id], items.indices.contains(index),
                  items[index].editedThumbnailForPresentation == nil
            else { continue }
            let identity = items[index].asset.source.portableIdentity
            let jobID = ImageWorkScheduler.JobID("frame-read:\(id.raw)")
            let generation = thumbnailGeneration
            let readPriority: ImageWorkScheduler.Priority =
                visibleSet.contains(id) ? priority(for: index) : .background
            pendingFrameReadIDs.insert(id)
            frameReadJobIDs.insert(jobID)
            let clock = ContinuousClock()
            let enqueuedAt = clock.now
            let isVisible = visibleSet.contains(id)
            let admitted = scheduler.enqueueFrameRead(
                id: jobID, priority: readPriority, speculative: !isVisible,
                onTerminal: { [weak self] outcome in
                    self?.finishFrameRead(id, jobID: jobID, generation: generation, outcome: outcome)
                },
                operation: { [weak self] in
                    let startedAt = clock.now
                    let frames = await store.readFrames(for: identity)
                    let readAt = clock.now
                    guard !Task.isCancelled else { return }
                    await self?.applyStoredFrames(
                        frames, itemID: id, identity: identity, generation: generation,
                        requireWorkingSet: true
                    )
                    KromoraObservability.thumbnailDiagnostic(
                        .thumbnailFrameRead,
                        detail: "visible=\(isVisible) queueMs=\((startedAt - enqueuedAt).milliseconds) "
                            + "readMs=\((readAt - startedAt).milliseconds) "
                            + "applyMs=\((clock.now - readAt).milliseconds) "
                            + "original=\(frames.original != nil) edited=\(frames.edited != nil)"
                    )
                }
            )
            if !admitted {
                pendingFrameReadIDs.remove(id)
                frameReadJobIDs.remove(jobID)
            }
        }
        return window.filter { indexByID[$0] != nil }
    }

    private func finishFrameRead(
        _ id: PhotoAssetID, jobID: ImageWorkScheduler.JobID, generation: UInt64,
        outcome: ImageWorkScheduler.TerminalOutcome
    ) {
        guard generation == thumbnailGeneration else { return }
        pendingFrameReadIDs.remove(id)
        frameReadJobIDs.remove(jobID)
        if outcome == .completed, isThumbnailInWorkingSet(id) {
            completedFrameReadIDs.insert(id)
        } else {
            completedFrameReadIDs.remove(id)
        }
        fillThumbnailQueue()
        resumeFrameReadWaiters()
    }

    private func resumeFrameReadWaiters() {
        let waiters = frameReadWaiters
        frameReadWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }

    /// Suspends until none of `ids` has a frame read queued or running. A read that is evicted,
    /// cancelled, or rejected also releases its waiters, so this can only delay, never wedge.
    private func waitForFrameReads(of ids: [PhotoAssetID]) async {
        while ids.contains(where: { pendingFrameReadIDs.contains($0) }) {
            await withCheckedContinuation { frameReadWaiters.append($0) }
        }
    }

    private func applyStoredFrames(
        _ frames: ThumbnailFrameStore.StoredFrames, itemID: PhotoAssetID,
        identity: PortablePhotoIdentity, generation: UInt64,
        surface: FrameLookupSurface = .gridOriginal, requireWorkingSet: Bool = false
    ) {
        guard generation == thumbnailGeneration,
              let index = itemIndex(for: itemID), case let item = items[index],
              (!requireWorkingSet || isThumbnailInWorkingSet(itemID)),
              item.asset.source.portableIdentity == identity else { return }
        if let hit = frames.edited {
            let result = FrameClassifier.classifyWithReason(
                hit.frame.metadata, against: FrameCurrentInputs(source: identity)
            )
            Task {
                await frameLookupLedger.record(
                    surface: surface == .launchHint ? surface : .gridEdited,
                    outcome: Self.ledgerOutcome(result)
                )
            }
            if result.classification.isPresentable {
                if item.applyStoredEditedThumbnail(hit.image, metadata: hit.frame.metadata) {
                    if item.adoptStoredGeometry(hit.frame.geometry) {
                        storedGeometryFallbackReflowCount += 1
                        cropGeneration += 1
                        invalidateCollectionProjection(notify: true)
                    }
                }
            }
        } else {
            Task {
                await frameLookupLedger.record(
                    surface: surface == .launchHint ? surface : .gridEdited,
                    outcome: frames.editedCorrupt ? .corrupt : .missingFile
                )
            }
        }
        if let hit = frames.original {
            let result = FrameClassifier.classifyWithReason(
                hit.frame.metadata,
                against: OriginalThumbnailSignature.currentInputs(for: identity)
            )
            Task {
                await frameLookupLedger.record(
                    surface: surface == .launchHint ? surface : .gridOriginal,
                    outcome: Self.ledgerOutcome(result)
                )
            }
            if result.classification == .exact, item.adoptStoredOriginalAspect(hit.frame.geometry) {
                storedGeometryFallbackReflowCount += 1
                invalidateCollectionProjection(notify: true)
            }
            if item.originalThumbnailForPresentation == nil && result.classification == .exact {
                PlatformThumbnailProvider.primeMemoryCache(
                    hit.image, identity: identity,
                    maxPixelSize: PlatformThumbnailProvider.libraryMaxPixelSize
                )
                item.setOriginalThumbnail(hit.image)
                item.asset.thumbnailState = .ready
            }
        } else {
            Task {
                await frameLookupLedger.record(
                    surface: surface == .launchHint ? surface : .gridOriginal,
                    outcome: frames.originalCorrupt ? .corrupt : .missingFile
                )
            }
        }
    }

    /// Apply completed launch reads only after the real grid viewport names the same asset.
    /// Current collection identity and generation checks fence page reuse and scrolling.
    func applyLaunchFrames(
        _ frames: [PhotoAssetID: (PortablePhotoIdentity, ThumbnailFrameStore.StoredFrames)]
    ) {
        for (id, candidate) in frames {
            applyStoredFrames(
                candidate.1, itemID: id, identity: candidate.0,
                generation: thumbnailGeneration, surface: .launchHint
            )
        }
    }

    private static func ledgerOutcome(
        _ result: (classification: FrameClassification, reason: FrameRejectionReason?)
    ) -> FrameLookupOutcome {
        switch result.classification {
        case .exact: .exact
        case .staleCompatible: .staleCompatible
        case .provisionalOnly: .provisionalOnly
        case .unusable: .rejected(result.reason ?? .sourceFingerprintMismatch)
        }
    }
    private func enqueueThumbnails() {
        // A package-backed collection must learn its real viewport before decoding source
        // originals. The viewport path first admits packed-frame reads, which may already hold
        // the last presented edited raster and final geometry.
        guard thumbnailFrameStore == nil else { return }
        if isThumbnailDemandDriven { fillThumbnailQueue(); return }
        for (index, item) in items.enumerated() where item.thumbnail == nil {
            guard scheduler.canQueueThumbnail else { return }
            enqueueThumbnail(for: item, at: index, generation: thumbnailGeneration)
        }
    }
    private func enqueueThumbnail(
        for item: Item, at index: Int, generation: UInt64,
        priority requested: ImageWorkScheduler.Priority? = nil
    ) {
        let id = thumbnailJobID(for: item)
        let clock = ContinuousClock()
        let enqueuedAt = clock.now
        scheduler.enqueue(id: id, lane: .thumbnail, priority: requested ?? priority(for: index)) { [weak self] in
            // Memory, then the package's packed frame, then a decode of the source — the last
            // only on a miss.
            let startedAt = clock.now
            let image = await self?.originalThumbnailProvider(
                item.url, item.url == nil ? item.imageData : nil,
                item.dataFingerprint, item.asset.source.portableIdentity,
                self?.thumbnailFrameStore, self?.frameLookupLedger ?? .shared,
                requested == .adjacentFilmstrip ? .filmstrip : .gridOriginal
            )
            guard !Task.isCancelled else { return }
            KromoraObservability.thumbnailDiagnostic(
                .thumbnailOriginalLoad,
                detail: "queueMs=\((startedAt - enqueuedAt).milliseconds) "
                    + "loadMs=\((clock.now - startedAt).milliseconds) loaded=\(image != nil)"
            )
            self?.applyThumbnail(image, itemID: item.id, generation: generation)
        }
        if scheduler.contains(id) { thumbnailJobIDs.insert(id); item.asset.thumbnailState = .loading }
    }
    private func applyThumbnail(_ thumbnail: CGImage?, itemID: PhotoAssetID, generation: UInt64) {
        guard generation == thumbnailGeneration, let index = itemIndex(for: itemID), case let item = items[index] else { return }
        thumbnailJobIDs.remove(thumbnailJobID(for: item))
        item.setOriginalThumbnail(thumbnail)
        item.asset.thumbnailState = thumbnail == nil ? .failed : .ready
        fillThumbnailQueue()
        // A full viewport can exceed the thumbnail queue. As each preview finishes, ask again
        // for the edited renders that were rejected while the queue held originals.
        scheduleVisibleEditedRefill()
    }

    /// Re-signal edited demand for the visible window. Originals arrive one decode at a time, and
    /// every refill signals every visible photo, so arrivals in the same main-actor turn share one
    /// pending refill. It runs after them and reads the window as it stands then. An arrival that
    /// finds a refill pending never needs its own: that refill has not started, so it will see
    /// the arrival's state.
    private func scheduleVisibleEditedRefill() {
        guard !visibleEditedRefillPending else { return }
        visibleEditedRefillPending = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.visibleEditedRefillPending = false
            for id in self.visibleEditedThumbnailIDs {
                self.onThumbnailDemand?(id, .background)
            }
        }
    }
    private func requestOriginalThumbnail(
        for id: PhotoAssetID, at index: Int, priority: ImageWorkScheduler.Priority
    ) {
        guard items.indices.contains(index), items[index].thumbnail == nil,
              !pendingFrameReadIDs.contains(id) else { return }
        thumbnailDemandIDs.insert(id)
        thumbnailDemandPriorities[id] = priority
        let jobID = thumbnailJobID(for: items[index])
        if !scheduler.contains(jobID) {
            enqueueThumbnail(
                for: items[index], at: index, generation: thumbnailGeneration, priority: priority
            )
        } else {
            scheduler.updatePriority(for: jobID, to: priority)
        }
    }
    private func scheduleVisibleEditedThumbnails() {
        guard !visibleEditedDemandScheduled else { return }
        visibleEditedDemandScheduled = true
        let demandGeneration = visibleEditedDemandGeneration
        Task { @MainActor [weak self] in
            guard let self else { return }
            // Let the complete visible window hydrate before admitting source decodes or edited
            // renders. This keeps a stored edited raster as the first paint and still queues an
            // original preview before refinement when the edited frame is missing.
            var ids = self.visibleEditedThumbnailIDs
            while true {
                await self.waitForFrameReads(of: ids)
                guard self.visibleEditedDemandGeneration == demandGeneration else { return }
                let latestIDs = self.visibleEditedThumbnailIDs
                guard latestIDs != ids else { break }
                ids = latestIDs
            }
            guard self.visibleEditedDemandGeneration == demandGeneration else { return }
            self.visibleEditedDemandScheduled = false
            for id in ids {
                guard let index = self.itemIndex(for: id) else { continue }
                self.requestOriginalThumbnail(for: id, at: index, priority: self.priority(for: index))
                self.onThumbnailDemand?(id, .background)
            }
        }
    }
    private func fillThumbnailQueue() {
        // Runs on every thumbnail arrival; a full queue needs no scan at all.
        guard scheduler.canQueueThumbnail else { return }
        let indices: [Int]
        if isThumbnailDemandDriven {
            // Only demanded or prepared photos can qualify, so walk those instead of the library.
            indices = thumbnailDemandIDs.union(preparedThumbnailIDs).compactMap { itemIndex(for: $0) }
        } else {
            indices = Array(items.indices)
        }
        let candidates = indices.filter {
            items[$0].thumbnail == nil && !pendingFrameReadIDs.contains(items[$0].id)
        }.sorted {
            let (lhs, rhs) = (priority(for: $0).rawValue, priority(for: $1).rawValue)
            return lhs != rhs ? lhs < rhs : $0 < $1
        }
        for index in candidates {
            guard scheduler.canQueueThumbnail else { return }
            let item = items[index]
            guard !scheduler.contains(thumbnailJobID(for: item)) else { continue }
            enqueueThumbnail(for: item, at: index, generation: thumbnailGeneration, priority: thumbnailDemandPriorities[item.id])
        }
    }
    private func prepareAdjacentThumbnails(
        around index: Int, requestsEditedThumbnails: Bool = true
    ) {
        guard isThumbnailDemandDriven else { return }
        let previousPreparedIDs = preparedThumbnailIDs
        // Slice the five-photo window around `index`; selection must not scan the whole library.
        let lower = min(max(0, index - 2), items.count)
        let window = lower..<max(lower, min(items.count, index + 3))
        let preparedIDs = items[window].map(\.id)
        var indexByID: [PhotoAssetID: Int] = [:]
        indexByID.reserveCapacity(window.count)
        for position in window { indexByID[items[position].id] = position }
        preparedThumbnailIDs = Set(preparedIDs)
        evictThumbnailsOutsideWorkingSet(previousPreparedIDs.subtracting(preparedThumbnailIDs))
        for id in preparedThumbnailIDs {
            thumbnailDemandPriorities[id] = .adjacentFilmstrip
        }
        _ = admitFrameReads(visible: preparedIDs, indexByID: indexByID, prefetch: false)
        fillThumbnailQueue()
        guard requestsEditedThumbnails else { return }
        for id in preparedThumbnailIDs { onThumbnailDemand?(id, .adjacentFilmstrip) }
    }
    private func reprioritizeThumbnails() { fillThumbnailQueue() }
    private func priority(for index: Int) -> ImageWorkScheduler.Priority {
        switch abs(index - selectedIndex) { case 0...2: return .adjacentFilmstrip; case 3...12: return .visibleGrid; default: return .background }
    }
    private func thumbnailJobID(for item: Item) -> ImageWorkScheduler.JobID {
        ImageWorkScheduler.JobID(item.url.map { "thumbnail:url:\($0.standardizedFileURL.path)" } ?? "thumbnail:item:\(item.id.raw)")
    }
    static func portableID(for photoID: PhotoAssetID) -> PortablePhotoAssetID? {
        guard photoID.raw.hasPrefix("portable:"), let uuid = UUID(uuidString: String(photoID.raw.dropFirst(9))) else { return nil }
        return PortablePhotoAssetID(uuid: uuid)
    }
    private static func photoID(for portableID: PortablePhotoAssetID) -> PhotoAssetID {
        PhotoAssetID(rawValue: "portable:\(portableID.raw)")
    }
}

typealias ImageCollection = ImageCollectionPresentationModel

private extension Duration {
    var milliseconds: Int {
        let parts = components
        return Int(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000)
    }
}
