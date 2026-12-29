import Foundation

/// The query and package operations needed by the bounded Library window. Keeping this seam
/// separate lets browsing behavior be tested without opening a package or constructing the app.
@MainActor
protocol LibraryBrowsingProviding: AnyObject {
    var queryPageSize: Int { get }
    var assetCount: Int { get }
    var portableSelectedIDs: Set<PortablePhotoAssetID> { get }
    var portableActiveID: PortablePhotoAssetID? { get }
    var libraryID: UUID { get }
    /// Advances whenever the index is replaced; demand for a page is scoped to one generation.
    var indexGeneration: UInt64 { get }
    func launchHintAssets(for ids: [PortablePhotoAssetID]) -> [PhotoAsset]
    func browsingWindow(pageIndex: Int, query: LibraryQuery) throws
        -> (assets: [PhotoAsset], totalCount: Int, pageSize: Int)
    func page(at pageIndex: Int, query: LibraryQuery) -> LibraryQueryPage
    func pageIndex(of assetID: PortablePhotoAssetID, query: LibraryQuery) -> Int?
    func facetCounts(query: LibraryQuery) async -> LibraryFacetCounts
    /// Filter and sort for `query` off the main actor so the synchronous page and selection calls
    /// that follow are cache hits. Returns early when the calling task is cancelled.
    func prepareOrdering(query: LibraryQuery) async
    /// Whether reading `pageIndex` of `query` now is a cache hit. A newly published index
    /// generation starts with no cached ordering, so this is false until `prepareOrdering` ran.
    func hasPreparedOrdering(for query: LibraryQuery, pageIndex: Int) -> Bool
    func browsingAssets(for items: [LibraryQueryItem]) throws -> [PhotoAsset]
    func browsingAssets(forIDs ids: [PortablePhotoAssetID]) throws -> [PhotoAsset]
    func select(_ assetID: PortablePhotoAssetID, additive: Bool)
    func setPortableSelection(_ assetIDs: [PortablePhotoAssetID], activeID: PortablePhotoAssetID?)
    /// Whether `selectAllPortable(query:)` for `query` now reads prepared matches. Page zero can be
    /// ready from a launch snapshot while the full match set is not, so Select All asks separately.
    func hasPreparedMatches(for query: LibraryQuery) -> Bool
    /// Select every id matching `query`, loaded or not. Callers check `hasPreparedMatches` first.
    func selectAllPortable(query: LibraryQuery)
    /// Narrow the selection to the ids `query` still matches.
    func restrictPortableSelection(to query: LibraryQuery)
    func togglePortableSelection(_ assetID: PortablePhotoAssetID)
    func resolveEmbeddedSourceURL(for assetID: PortablePhotoAssetID) throws -> URL
    func materializedAsset(for assetID: PortablePhotoAssetID) async throws -> PhotoAsset
    func updateLibraryState(for assetID: PortablePhotoAssetID, rating: Int, flag: PhotoFlag) throws
    /// Queue culling changes for a coalesced, serial, off-main write.
    func enqueueLibraryStateUpdates(
        _ updates: [PortableLibrarySession.LibraryStateUpdate],
        onFailure: @escaping @MainActor (Error) -> Void
    )
    /// The newest queued, in-flight, or still-dirty culling state for an asset, if any.
    func newestLibraryState(for assetID: PortablePhotoAssetID)
        -> PortableLibrarySession.LibraryStateUpdate?
    /// Rebuild the disposable index from package membership (the package is canonical).
    func rebuildIndex() throws
    /// Advances on every user selection change, never on query narrowing.
    var portableSelectionRevision: UInt64 { get }
    /// Whether the published index lists `assetID` as live, whatever the browsing query.
    func indexContains(_ assetID: PortablePhotoAssetID) -> Bool
    /// Whether package membership, not the disposable index, lists `assetID` as live.
    func packageContainsMember(_ assetID: PortablePhotoAssetID) async -> Bool
    /// Rebuild the disposable index from membership off the main actor, then install it.
    func rebuildIndexOffMain() async throws
}

extension LibraryBrowsingProviding {
    /// Ids per index lookup when a bulk action resolves the metadata of an authoritative selection.
    static var bulkSelectionChunkSize: Int { 500 }

    /// Resolve `ids` to browsing assets one bounded chunk at a time, so a library-wide selection
    /// never materializes every asset in one call. Nothing is read or decoded from an original.
    /// When a chunk fails, its ids are retried one at a time so a single bad projection cannot
    /// hide the rest. Returns the ids that still could not be resolved; callers must report them.
    func forEachBrowsingAssetChunk(
        forIDs ids: [PortablePhotoAssetID], _ body: ([PhotoAsset]) -> Void
    ) -> [PortablePhotoAssetID] {
        let size = Self.bulkSelectionChunkSize
        var unresolved: [PortablePhotoAssetID] = []
        for start in stride(from: 0, to: ids.count, by: size) {
            let chunk = Array(ids[start..<min(ids.count, start + size)])
            if let assets = try? browsingAssets(forIDs: chunk) {
                body(assets)
                continue
            }
            var recovered: [PhotoAsset] = []
            for id in chunk {
                if let assets = try? browsingAssets(forIDs: [id]) {
                    recovered += assets
                } else {
                    unresolved.append(id)
                }
            }
            body(recovered)
        }
        return unresolved
    }
}

extension PortableLibrarySession: LibraryBrowsingProviding {
    var queryPageSize: Int { queryController.pageSize }
    func rebuildIndex() throws { _ = try refreshIndex() }
}

protocol LaunchHintFrameReading: Sendable {
    func readFrames(for identity: PortablePhotoIdentity) async -> ThumbnailFrameStore.StoredFrames
}

extension ThumbnailFrameStore: LaunchHintFrameReading {}

@MainActor
protocol LibraryBrowsingDestination: AnyObject {
    var portableQuery: LibraryQuery { get set }
    var libraryDeletionConfirmation: LibraryDeletionConfirmation? { get set }
    var isLibraryGridShowing: Bool { get }
    func showLibraryGridIfActive()
    func openPortableLibraryAsset(url: URL, assetID: PhotoAssetID)
    func selectCollectionImage(at index: Int)
    func setLibraryStatusMessage(_ message: String)
    func presentLibraryError(_ message: String)
    func deleteLibraryItems(_ candidates: [ImageCollection.DeletionCandidate]) async
        -> LibraryDeletionResult
}

/// Owns the sequencing between the query authority and its bounded `ImageCollection` window.
/// The destination remains responsible for opening sources and cross-feature deletion cleanup.
@MainActor
final class LibraryBrowsingCoordinator {
    private let collection: ImageCollection
    private var library: (any LibraryBrowsingProviding)?
    private let scheduler: ImageWorkScheduler?
    private let frameStore: (any LaunchHintFrameReading)?
    private let hintsStore: LaunchHintsStore?
    weak var destination: (any LibraryBrowsingDestination)?
    private var launchHints: LaunchHints?
    private var hintsLoadStarted = false
    private var hintIDsAdmitted = false
    private var hintedAssets: [PortablePhotoAssetID: PhotoAsset] = [:]
    private var hintQueue: [PortablePhotoAssetID] = []
    private var hintJobs: [PortablePhotoAssetID: ImageWorkScheduler.JobID] = [:]
    private var completedHintFrames: [PhotoAssetID: (PortablePhotoIdentity, ThumbnailFrameStore.StoredFrames)] = [:]
    private var latestVisibleIDs: [PhotoAssetID] = []
    private var pendingLaunchHintsWrite: LaunchHints?
    private var launchHintsWriteTask: Task<Void, Never>?
    private var launchStartedAt = ContinuousClock.now
    private var metrics = LaunchHydrationMetrics()
    private var launchReadSuperseded = false
    private var hasPublishedVisibleIDs = false
    /// The newest query change whose ordering is still being prepared off the main actor. Until it
    /// installs, the grid and selection keep showing the previous query's window.
    private var queryPreparationTask: Task<Void, Never>?
    /// The index-update publication waiting on, or draining through, off-main preparation.
    private var pendingIndexUpdate: IndexUpdate?
    private var indexUpdateTask: Task<Void, Never>?
    /// An open-by-id retry waiting on off-main ordering preparation.
    private var assetOpenTask: Task<Void, Never>?
    /// A Select All waiting for its query's matches to be prepared off the main actor.
    private var selectAllTask: Task<Void, Never>?
    /// The page the loaded window needs next, while its ordering is prepared off the main actor.
    /// Every appearance callback and keyboard step for the same demand joins `nextPageTask`.
    private var nextPageDemand: NextPageDemand?
    private var nextPageTask: Task<Void, Never>?
    /// A keyboard move that reached the tail of the window before `nextPageDemand` faulted in.
    private var pendingGridStep: PendingGridStep?

    /// The page demand, scoped to the library, query, index generation, and page it was made for.
    private struct NextPageDemand: Equatable {
        let libraryID: UUID
        let indexGeneration: UInt64
        let query: LibraryQuery
        let pageIndex: Int
    }

    /// A grid move waiting for `pageIndex`. It moves from the selection it was pressed in, so it
    /// is applied only while that selection and the query still hold.
    private struct PendingGridStep {
        let pageIndex: Int
        var rowDelta: Int
        var columnDelta: Int
        let selection: Set<PortablePhotoAssetID>
        let activeID: PortablePhotoAssetID?
        let query: LibraryQuery
    }

    /// A window publication caused by a new index generation (launch, index load, import merge,
    /// rebuild). `apply` is the synchronous publish; it only runs once the destination query's
    /// ordering is cached, so it never filters or sorts on the main actor.
    struct IndexUpdate {
        enum Kind { case merge, reload }
        var kind: Kind
        var apply: @MainActor () throws -> Void
        var onFailure: @MainActor (Error) -> Void
    }

    private(set) var hasPublishedFirstIndexPage = false
    private(set) var hasPublishedVisibleWindow = false
    var onViewportPublished: (@MainActor @Sendable ([PhotoAssetID]) -> Void)?

    var launchHintRecencyOrder: [PortablePhotoAssetID] {
        guard let launchHints else { return [] }
        var seen = Set<PortablePhotoAssetID>()
        return ([launchHints.activeAssetID].compactMap { $0 } + launchHints.visibleAssetIDs)
            .filter { seen.insert($0).inserted }
    }

    var launchHydrationMetrics: LaunchHydrationMetrics { metrics }

    init(
        collection: ImageCollection,
        library: (any LibraryBrowsingProviding)?,
        destination: (any LibraryBrowsingDestination)? = nil,
        scheduler: ImageWorkScheduler? = nil,
        frameStore: (any LaunchHintFrameReading)? = nil,
        hintsStore: LaunchHintsStore? = nil
    ) {
        self.collection = collection
        self.library = library
        self.destination = destination
        self.scheduler = scheduler
        self.frameStore = frameStore
        self.hintsStore = hintsStore
        collection.onVisibleIDsPublished = { [weak self] ids in self?.visibleIDsPublished(ids) }
    }

    /// Called after a window is published or merged, and when a merge fails.
    var onWindowPublished: (() -> Void)?

    func reloadPortableCollection() throws { try reloadPortableWindow(pageIndex: 0) }

    /// Rebuild the disposable index from package membership, then republish the first page. This
    /// is the recovery path for an index that disagrees with the package.
    func rebuildPortableIndex() throws {
        try library?.rebuildIndex()
        publishIndexUpdate(IndexUpdate(
            kind: .reload,
            apply: { [weak self] in try self?.reloadPortableWindow(pageIndex: 0) },
            onFailure: { [weak self] error in
                self?.destination?.presentLibraryError(
                    "The library index could not be refreshed: \(error.localizedDescription)")
            }
        ))
    }

    /// `reloadPortableCollection` for callers that open or select what they just imported: the new
    /// index generation's ordering is prepared off the main actor first.
    func reloadPortableCollectionPrepared() async throws {
        if let library, let destination {
            while !Task.isCancelled {
                let query = destination.portableQuery
                if library.hasPreparedOrdering(for: query, pageIndex: 0) { break }
                await library.prepareOrdering(query: query)
                guard !Task.isCancelled else { return }
            }
        }
        guard !Task.isCancelled else { return }
        try reloadPortableWindow(pageIndex: 0)
    }

    /// Waits until every index-update publication and open retry has drained.
    func waitForIndexUpdate() async {
        await indexUpdateTask?.value
        await assetOpenTask?.value
    }

    /// Waits for the outstanding next-page demand to fault in its page, or to be dropped.
    func waitForNextPage() async {
        await nextPageTask?.value
    }

    /// Publishes a window update for a newly published index generation. The new generation's
    /// query controller starts with an empty ordering cache, so when the destination query is not
    /// cached the ordering is prepared off the main actor first; the previously published window
    /// and selection stay up meanwhile. Requests arriving during preparation coalesce (a reload
    /// supersedes a merge, the newest closures win), and a completion is discarded when the
    /// destination query changed meanwhile, because the query-change path republishes it.
    func publishIndexUpdate(_ update: IndexUpdate) {
        // A next-page read belongs to the index generation that produced its visible window.
        // Drop it before preparing/publishing a replacement generation so an old window cannot
        // receive one page from the new ordering.
        cancelNextPageDemand()
        var update = update
        if let pending = pendingIndexUpdate, pending.kind == .reload { update.kind = .reload }
        pendingIndexUpdate = update
        guard indexUpdateTask == nil else { return }
        if isOrderingReady(for: update.kind) {
            drainReadyIndexUpdate()
            return
        }
        indexUpdateTask = Task { [weak self] in
            await self?.drainIndexUpdates()
            self?.indexUpdateTask = nil
        }
    }

    /// Schedule a reload whose synchronous work must wait for the destination query's ordering.
    /// This is for synchronous import callbacks that cannot await preparation themselves.
    func publishReloadedWindow(
        apply: @escaping @MainActor () throws -> Void,
        onFailure: @escaping @MainActor (Error) -> Void
    ) {
        publishIndexUpdate(.init(kind: .reload, apply: apply, onFailure: onFailure))
    }

    /// Folds assets committed by a running import into the window, preparing the new index
    /// generation's ordering off the main actor first.
    func publishMergedImports() {
        let merge = IndexUpdate(
            kind: .merge,
            apply: { [weak self] in try self?.mergeCommittedImports() },
            onFailure: { [weak self] error in
                self?.onWindowPublished?()
                self?.destination?.presentLibraryError(
                    "The imported photos could not be added to the library: "
                        + error.localizedDescription)
            }
        )
        publishIndexUpdate(merge)
    }

    private func isOrderingReady(for kind: IndexUpdate.Kind) -> Bool {
        guard let library, let destination else { return true }
        let pageIndex = kind == .merge && collection.isPortableWindowed ? collection.portablePageIndex : 0
        return library.hasPreparedOrdering(for: destination.portableQuery, pageIndex: pageIndex)
    }

    private func drainReadyIndexUpdate() {
        guard let update = pendingIndexUpdate else { return }
        pendingIndexUpdate = nil
        do { try update.apply() } catch { update.onFailure(error) }
    }

    private func drainIndexUpdates() async {
        while let pending = pendingIndexUpdate {
            guard let library, let destination else { break }
            if !isOrderingReady(for: pending.kind) {
                let query = destination.portableQuery
                await library.prepareOrdering(query: query)
                if Task.isCancelled { break }
                guard destination.portableQuery == query else {
                    pendingIndexUpdate = nil
                    break
                }
            }
            drainReadyIndexUpdate()
        }
        if Task.isCancelled { pendingIndexUpdate = nil }
    }

    /// Propagate a package ratio-only repair into retained cells without rebuilding their assets
    /// or admitting any new thumbnail work.
    func applyPresentedAspectRatioUpdates(_ updates: [PortablePhotoAssetID: Double]) {
        collection.applyPresentedAspectRatioUpdates(updates)
    }

    func reloadPortableWindow(pageIndex: Int = 0) throws {
        guard let library, let destination else { return }
        let query = destination.portableQuery
        let window = try library.browsingWindow(pageIndex: pageIndex, query: query)
        publishPortableWindow(window, pageIndex: pageIndex, query: query)
    }

    /// Installs a window already read for `query`. Callers read first, so a read that throws leaves
    /// the grid and selection exactly as they were.
    private func publishPortableWindow(
        _ window: (assets: [PhotoAsset], totalCount: Int, pageSize: Int),
        pageIndex: Int,
        query: LibraryQuery
    ) {
        guard let destination else { return }
        if pageIndex == 0, metrics.timeToFirstIndexPageMilliseconds == nil {
            hasPublishedFirstIndexPage = true
            metrics.timeToFirstIndexPageMilliseconds = elapsedMilliseconds
            KromoraObservability.event(.launchFirstIndexPage,
                detail: "first_index_ms=\(metrics.timeToFirstIndexPageMilliseconds ?? 0)")
        }
        collection.loadPortableWindow(
            assets: window.assets, totalCount: window.totalCount,
            pageIndex: pageIndex, pageSize: window.pageSize, query: query
        )
        syncPortableSelection()
        destination.showLibraryGridIfActive()
        collection.beginThumbnailDemand()
        if pageIndex == 0 { admitHintsAgainstPublishedIndex() }
        onWindowPublished?()
    }

    /// Fold assets committed by a running import into the loaded window. Unlike
    /// `reloadPortableWindow`, this keeps every loaded page, the existing cells and their
    /// thumbnails, the selection, and the scroll position: only new cells are created.
    func mergeCommittedImports() throws {
        guard let library, let destination else { return }
        guard collection.isPortableWindowed else {
            try reloadPortableWindow(pageIndex: 0)
            return
        }
        let query = destination.portableQuery
        var ordered: [LibraryQueryItem] = []
        var totalCount = collection.portableTotalCount ?? 0
        for pageIndex in 0...collection.portablePageIndex {
            let page = library.page(at: pageIndex, query: query)
            ordered.append(contentsOf: page.items)
            totalCount = page.totalCount
        }
        let orderedIDs = ordered.map { PhotoAssetID(rawValue: "portable:\($0.assetID.raw)") }
        let known = Set(collection.items.map(\.id))
        let fresh = zip(ordered, orderedIDs).filter { !known.contains($0.1) }.map(\.0)
        let assets = try library.browsingAssets(for: fresh)
        collection.mergePortableWindow(
            orderedIDs: orderedIDs, newAssets: assets, totalCount: totalCount
        )
        syncPortableSelection()
        destination.showLibraryGridIfActive()
        onWindowPublished?()
    }

    /// Supplies the opened library to a coordinator composed before the package was open.
    func bind(library: any LibraryBrowsingProviding) {
        cancelNextPageDemand()
        self.library = library
    }

    func prepareLaunchHints() { loadLaunchHints() }

    private func loadLaunchHints() {
        guard let library, let hintsStore, !hintsLoadStarted, !launchReadSuperseded else { return }
        hintsLoadStarted = true
        let libraryID = library.libraryID
        Task { [weak self] in
            let result = await hintsStore.load(for: libraryID)
            guard let self, !self.launchReadSuperseded else { return }
            switch result {
            case .missing:
                self.metrics.validation = "missing"
                KromoraObservability.event(.launchHintsValidation, detail: "missing")
            case .invalid:
                self.metrics.validation = "invalid-or-wrong-library"
                KromoraObservability.event(.launchHintsValidation, detail: "invalid")
            case .valid(let hints):
                self.metrics.validation = "valid"
                self.launchHints = hints
                KromoraObservability.event(.launchHintsValidation, detail: "valid count=\(hints.visibleAssetIDs.count)")
                self.admitHintsAgainstPublishedIndex()
            }
        }
    }

    private func admitHintsAgainstPublishedIndex() {
        guard !hintIDsAdmitted, !launchReadSuperseded, let library, let hints = launchHints,
              library.assetCount > 0 else { return }
        hintIDsAdmitted = true
        let assets = library.launchHintAssets(
            for: Array(hints.visibleAssetIDs.prefix(LaunchHintReadPolicy.maximumHintedIDs))
        )
        hintedAssets = Dictionary(assets.map { asset in
            (PortablePhotoAssetID.compatibility(from: asset.id), asset)
        }, uniquingKeysWith: { first, _ in first })
        hintQueue = assets.map { PortablePhotoAssetID.compatibility(from: $0.id) }
        admitNextHintReads()
    }

    private func admitNextHintReads() {
        guard !launchReadSuperseded, let scheduler, let frameStore else { return }
        while hintJobs.count < LaunchHintReadPolicy.maxConcurrentReads, !hintQueue.isEmpty {
            let id = hintQueue.removeFirst()
            guard let asset = hintedAssets[id] else { continue }
            let jobID = ImageWorkScheduler.JobID("launch-frame-read:\(id.raw)")
            let identity = asset.source.portableIdentity
            hintJobs[id] = jobID
            _ = scheduler.enqueueFrameRead(
                id: jobID, priority: .background, speculative: true,
                onTerminal: { [weak self] outcome in
                    guard let self else { return }
                    self.hintJobs.removeValue(forKey: id)
                    if outcome == .completed, !self.launchReadSuperseded { self.admitNextHintReads() }
                },
                operation: { [weak self] in
                    let frames = await frameStore.readFrames(for: identity)
                    guard !Task.isCancelled else { return }
                    await MainActor.run {
                        guard let self, !self.launchReadSuperseded else { return }
                        self.metrics.readCount += 1
                        let frameBytes = UInt64((frames.edited?.frame.rasterData.count ?? 0)
                            + (frames.original?.frame.rasterData.count ?? 0))
                        self.metrics.bytesRead += frameBytes
                        if frames.edited != nil || frames.original != nil { self.metrics.usefulHits += 1 }
                        self.completedHintFrames[PhotoAssetID(rawValue: "portable:\(id.raw)")] = (identity, frames)
                    }
                }
            )
        }
    }

    private func visibleIDsPublished(_ ids: [PhotoAssetID]) {
        guard library != nil else { return }
        latestVisibleIDs = ids
        hasPublishedVisibleWindow = true
        onViewportPublished?(ids)
        guard !hasPublishedVisibleIDs else {
            scheduleLaunchHintsIfVisible()
            return
        }
        hasPublishedVisibleIDs = true
        // The viewport is canonical. Flush only already completed matching hints into the
        // collection, then cancel queued/running speculative reads before admitting normal work.
        launchReadSuperseded = true
        for jobID in hintJobs.values { scheduler?.cancel(id: jobID) }
        metrics.superseded += hintQueue.count + hintJobs.count
        hintJobs.removeAll()
        hintQueue.removeAll()
        let visible = Set(ids)
        let useful = completedHintFrames.filter { visible.contains($0.key) }
        collection.applyLaunchFrames(useful)
        completedHintFrames.removeAll()
        metrics.timeToVisibleWindowMilliseconds = elapsedMilliseconds
        KromoraObservability.event(.launchHintsSuperseded,
            detail: "superseded=\(metrics.superseded) useful=\(useful.count) bytes=\(metrics.bytesRead) reads=\(metrics.readCount)")
        KromoraObservability.event(.launchHydrationComplete,
            detail: "validation=\(metrics.validation) useful=\(metrics.usefulHits) superseded=\(metrics.superseded) bytes=\(metrics.bytesRead) reads=\(metrics.readCount) visible_ms=\(metrics.timeToVisibleWindowMilliseconds ?? 0) first_index_ms=\(metrics.timeToFirstIndexPageMilliseconds ?? 0)")
        scheduleLaunchHintsIfVisible()
    }

    private func scheduleLaunchHintsIfVisible() {
        guard !latestVisibleIDs.isEmpty, let library else { return }
        let hints = LaunchHints(
            libraryID: library.libraryID, activeAssetID: library.portableActiveID,
            visibleAssetIDs: latestVisibleIDs.compactMap(Self.portableID(for:))
        )
        pendingLaunchHintsWrite = hints
        guard launchHintsWriteTask == nil else { return }
        launchHintsWriteTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let self else { return }
            let latest = self.pendingLaunchHintsWrite
            self.pendingLaunchHintsWrite = nil
            if let latest { await self.hintsStoreWrite(latest) }
            self.launchHintsWriteTask = nil
        }
    }

    private var elapsedMilliseconds: Double {
        let elapsed = launchStartedAt.duration(to: .now).components
        return Double(elapsed.seconds) * 1_000
            + Double(elapsed.attoseconds) / 1_000_000_000_000_000
    }

    private func hintsStoreWrite(_ hints: LaunchHints) async {
        await hintsStore?.scheduleWrite(hints)
    }

    func shutdown() async {
        queryPreparationTask?.cancel()
        queryPreparationTask = nil
        indexUpdateTask?.cancel()
        indexUpdateTask = nil
        assetOpenTask?.cancel()
        assetOpenTask = nil
        selectAllTask?.cancel()
        selectAllTask = nil
        pendingIndexUpdate = nil
        cancelNextPageDemand()
        await flushLaunchHints()
        await hintsStore?.shutdown()
    }

    /// Writes debounced launch hints now instead of at the next viewport publish or shutdown
    /// (KRMA-1324 background checkpoint). Hints are device-local navigation state resolved
    /// against stable IDs at open; they flush independently of durable edits, so a failed
    /// edit checkpoint never strands the last library/asset/selection position.
    func flushLaunchHints() async {
        launchHintsWriteTask?.cancel()
        if let launchHintsWriteTask { await launchHintsWriteTask.value }
        launchHintsWriteTask = nil
        if let pendingLaunchHintsWrite { await hintsStoreWrite(pendingLaunchHintsWrite) }
        pendingLaunchHintsWrite = nil
    }


    /// Faults in the page after the loaded window when `currentIndex` is near its tail. Repeated
    /// calls for the same page share one demand, so the page is prepared and appended once.
    func loadMorePortableIfNeeded(currentIndex: Int) {
        guard let library, collection.isPortableWindowed, collection.portableHasMorePages
        else { return }
        let loaded = collection.items.count
        guard currentIndex >= loaded - collection.portablePageSize else { return }
        let nextPage = collection.portablePageIndex + 1
        // Continue the loaded window's own query: while a query change is being prepared,
        // `destination.portableQuery` is already the new one but the window is still the old one.
        let query = collection.portableQuery
        guard library.hasPreparedOrdering(for: query, pageIndex: nextPage) else {
            requestNextPage(pageIndex: nextPage, query: query)
            return
        }
        appendNextPage(nextPage, query: query)
    }

    /// Requests `pageIndex` of `query` for the current library and index generation. While that
    /// demand is outstanding, the same request joins its task instead of starting another, so the
    /// ordering is prepared once and the page is appended once. A different demand supersedes it.
    private func requestNextPage(pageIndex: Int, query: LibraryQuery) {
        guard let library else { return }
        let demand = NextPageDemand(
            libraryID: library.libraryID, indexGeneration: library.indexGeneration,
            query: query, pageIndex: pageIndex
        )
        guard demand != nextPageDemand else { return }
        nextPageTask?.cancel()
        // A step waiting on the superseded demand may be for a page this demand will not fault in.
        pendingGridStep = nil
        nextPageDemand = demand
        nextPageTask = Task { [weak self] in
            // The index can be replaced while preparation runs; preparing again is cheap when the
            // ordering for the current generation is already installed.
            while !Task.isCancelled, !library.hasPreparedOrdering(for: query, pageIndex: pageIndex) {
                await library.prepareOrdering(query: query)
            }
            guard !Task.isCancelled, let self, self.nextPageDemand == demand else { return }
            self.appendNextPage(pageIndex, query: query)
        }
    }

    /// Ends every page demand and drops any step waiting on it. Cancelling the task keeps a
    /// superseded preparation from appending a page, and clearing the demand lets a later request
    /// for the same page start fresh.
    private func cancelNextPageDemand() {
        nextPageTask?.cancel()
        nextPageTask = nil
        nextPageDemand = nil
        pendingGridStep = nil
    }

    /// Appends `pageIndex` of `query` to the loaded window, then applies the keyboard move that was
    /// waiting for it. Callers guarantee the ordering is prepared, so the read is a cache hit. The
    /// append is skipped when the window moved on, and the step goes with it.
    private func appendNextPage(_ pageIndex: Int, query: LibraryQuery) {
        let step = pendingGridStep
        cancelNextPageDemand()
        guard let library, collection.isPortableWindowed, collection.portableQuery == query,
              collection.portablePageIndex + 1 == pageIndex,
              let window = try? library.browsingWindow(pageIndex: pageIndex, query: query)
        else { return }
        collection.appendPortableWindow(assets: window.assets, pageIndex: pageIndex)
        if let step, step.pageIndex == pageIndex, pendingStepApplies(step) {
            moveGridSelection(rowDelta: step.rowDelta, columnDelta: step.columnDelta)
        }
    }

    /// Whether a pending step still moves from the selection and query it was pressed in.
    private func pendingStepApplies(_ step: PendingGridStep) -> Bool {
        guard let library, let destination else { return false }
        return destination.portableQuery == step.query
            && collection.portableQuery == step.query
            && library.portableSelectedIDs == step.selection
            && library.portableActiveID == step.activeID
    }

    func setPortableFilter(_ filter: LibraryFilter) {
        guard let destination, destination.portableQuery.filter != filter else { return }
        destination.portableQuery.filter = filter
        commitPortableQuery()
    }

    func setPortableFacets(_ facets: LibraryFacetSelection) {
        guard let destination, destination.portableQuery.facets != facets else { return }
        destination.portableQuery.facets = facets
        commitPortableQuery()
    }

    func clearPortableFilters() {
        guard let destination, destination.portableQuery.hasActiveFilters else { return }
        destination.portableQuery = destination.portableQuery.clearingFilters()
        commitPortableQuery()
    }

    func portableFacetCounts(query: LibraryQuery) async -> LibraryFacetCounts? {
        guard let library else { return nil }
        return await library.facetCounts(query: query)
    }

    func setPortableSort(_ sort: LibraryQuerySort) {
        guard let destination, destination.portableQuery.sort != sort else { return }
        destination.portableQuery.sort = sort
        commitPortableQuery()
    }

    func setPortableSearch(_ text: String?) {
        guard let destination else { return }
        let normalized = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = (normalized?.isEmpty == false) ? normalized : nil
        guard destination.portableQuery.searchText != next else { return }
        destination.portableQuery.searchText = next
        commitPortableQuery()
    }

    /// Waits for the newest query change to finish preparing and publishing.
    func waitForQueryPreparation() async {
        await queryPreparationTask?.value
    }

    /// Publishes the destination's new query without sorting on the main actor. The ordering is
    /// prepared off-main first; only then are the selection narrowed and page 0 reloaded, both as
    /// cache hits, in one main-actor turn. The previous window and selection stay on screen
    /// meanwhile, so the grid never shows an empty or half-switched state. A newer change cancels
    /// and supersedes an older one, so out-of-order completion cannot install a stale window.
    private func commitPortableQuery() {
        queryPreparationTask?.cancel()
        queryPreparationTask = nil
        // Page demand and a pending move belong to the query being replaced.
        cancelNextPageDemand()
        guard let library, let destination else { return }
        let query = destination.portableQuery
        queryPreparationTask = Task { [weak self] in
            await library.prepareOrdering(query: query)
            guard let self, !Task.isCancelled,
                  let destination = self.destination, destination.portableQuery == query
            else { return }
            self.publishPortableQuery(query, library: library, destination: destination)
        }
    }

    /// Reads the first page of `query`, and only then narrows the selection and installs the page.
    /// A failed read changes nothing on screen: the query reverts to the one the grid still shows,
    /// so the filter controls match the window and selection, and the failure is reported.
    private func publishPortableQuery(
        _ query: LibraryQuery,
        library: any LibraryBrowsingProviding,
        destination: any LibraryBrowsingDestination
    ) {
        let window: (assets: [PhotoAsset], totalCount: Int, pageSize: Int)
        do {
            window = try library.browsingWindow(pageIndex: 0, query: query)
        } catch {
            destination.portableQuery = collection.portableQuery
            destination.presentLibraryError(
                "The library could not apply that filter, sort, or search: "
                    + error.localizedDescription)
            return
        }
        library.restrictPortableSelection(to: query)
        publishPortableWindow(window, pageIndex: 0, query: query)
    }

    /// The Select All command. A package-backed library selects every id the current query
    /// matches, whether or not its row is loaded, then mirrors that into the visible rows. The
    /// matches come from the query's prepared ordering, so no filter or sort runs on the main actor.
    func selectAllInGrid() {
        // No package authority (a collection without a bound library) keeps the loaded-item
        // Select All.
        guard let library, let destination, collection.isPortableWindowed else {
            collection.selectAll()
            return
        }
        let query = destination.portableQuery
        guard library.hasPreparedMatches(for: query) else {
            selectAllTask?.cancel()
            selectAllTask = Task { [weak self] in await self?.selectAllWhenPrepared(query: query) }
            return
        }
        library.selectAllPortable(query: query)
        syncPortableSelection()
    }

    /// Waits for a Select All that is still preparing its matches, or has been dropped.
    func waitForSelectAll() async {
        await selectAllTask?.value
    }

    /// Prepares the matches of `query` off the main actor, then selects them unless the query
    /// changed or the task was superseded. The index can be replaced during preparation, so the
    /// matches are prepared again until the current generation has them installed. The final check
    /// and the selection run in one main-actor turn, so they read the same generation.
    private func selectAllWhenPrepared(query: LibraryQuery) async {
        while !Task.isCancelled, destination?.portableQuery == query,
            let library, !library.hasPreparedMatches(for: query)
        {
            await library.prepareOrdering(query: query)
        }
        guard !Task.isCancelled, destination?.portableQuery == query,
            let library, library.hasPreparedMatches(for: query)
        else { return }
        library.selectAllPortable(query: query)
        syncPortableSelection()
    }

    func selectPortableItem(at index: Int, modifiers: LibrarySelectionModel.Modifiers = []) {
        guard let library, collection.items.indices.contains(index) else { return }
        let photoID = collection.items[index].id
        guard let portableID = Self.portableID(for: photoID) else { return }
        if modifiers.contains(.shift) {
            collection.select(at: index, modifiers: modifiers)
            let selectedIDs = collection.selectedItems.compactMap { Self.portableID(for: $0.id) }
            let activeID = collection.selectedItem.flatMap { Self.portableID(for: $0.id) }
            library.setPortableSelection(selectedIDs, activeID: activeID)
        } else if modifiers.contains(.command) {
            library.togglePortableSelection(portableID)
            collection.select(at: index, modifiers: modifiers)
        } else {
            let clock = ContinuousClock()
            let start = clock.now
            library.select(portableID, additive: false)
            let afterLibrary = clock.now
            collection.select(at: index, modifiers: modifiers)
            let afterCollection = clock.now
            syncPortableSelection()
            let afterSync = clock.now
            KromoraObservability.photoSwitchPhase(
                "selectPortableItem.steps", since: nil,
                detail: "librarySelectMs=\(Self.milliseconds(afterLibrary - start)) "
                    + "collectionSelectMs=\(Self.milliseconds(afterCollection - afterLibrary)) "
                    + "syncSelectionMs=\(Self.milliseconds(afterSync - afterCollection))"
            )
            return
        }
        syncPortableSelection()
    }

    /// Puts a snapshotted selection back, through the same single authority ordinary
    /// selection uses. The portable library owns the full ID set (loaded rows or not), so
    /// the snapshot is stored there and mirrored into the visible window; a collection
    /// without a bound library restores locally. This backs selection-mode cancellation
    /// on mobile: leaving the mode without confirming returns the user to the selection
    /// they had when they entered it, by stable asset ID.
    func restoreSelection(_ snapshot: LibrarySelectionModel) {
        guard collection.isPortableWindowed, let library else {
            collection.restoreSelection(snapshot)
            return
        }
        library.setPortableSelection(
            snapshot.selectedIDs.compactMap(Self.portableID(for:)),
            activeID: snapshot.activeID.flatMap(Self.portableID(for:)))
        syncPortableSelection()
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return Int(parts.seconds * 1000 + parts.attoseconds / 1_000_000_000_000_000)
    }

    func selectNextPortableInGrid() {
        selectPortableInGrid(rowDelta: 0, columnDelta: 1)
    }

    func selectPreviousPortableInGrid() {
        selectPortableInGrid(rowDelta: 0, columnDelta: -1)
    }

    func selectPortableRowBelowInGrid() {
        selectPortableInGrid(rowDelta: 1, columnDelta: 0)
    }

    func selectPortableRowAboveInGrid() {
        selectPortableInGrid(rowDelta: -1, columnDelta: 0)
    }

    /// Moves the grid selection by whole rows (`collection.libraryGridColumns` items) or single
    /// items. A move that would land past the tail faults in the next page first, and the move
    /// happens once that page is in the window: it is not taken against the old tail. Presses made
    /// while the page is pending add to the same move.
    private func selectPortableInGrid(rowDelta: Int, columnDelta: Int) {
        if let step = pendingGridStep {
            if pendingStepApplies(step) {
                pendingGridStep?.rowDelta += rowDelta
                pendingGridStep?.columnDelta += columnDelta
                return
            }
            // The selection or query moved on, so the waiting move no longer starts here.
            pendingGridStep = nil
        }
        let columns = max(1, collection.libraryGridColumns)
        let target = collection.selectedIndex + rowDelta * columns + columnDelta
        if target > collection.items.count - 1, collection.portableHasMorePages, let library {
            let query = collection.portableQuery
            let pageIndex = collection.portablePageIndex + 1
            guard library.hasPreparedOrdering(for: query, pageIndex: pageIndex) else {
                requestNextPage(pageIndex: pageIndex, query: query)
                pendingGridStep = PendingGridStep(
                    pageIndex: pageIndex, rowDelta: rowDelta, columnDelta: columnDelta,
                    selection: library.portableSelectedIDs, activeID: library.portableActiveID,
                    query: query
                )
                return
            }
            appendNextPage(pageIndex, query: query)
        }
        moveGridSelection(rowDelta: rowDelta, columnDelta: columnDelta)
    }

    /// Moves the selection by the given rows and columns within the loaded window. A downward step
    /// still short of the target row lands on the last item, but only when a later row exists.
    private func moveGridSelection(rowDelta: Int, columnDelta: Int) {
        let columns = max(1, collection.libraryGridColumns)
        let current = collection.selectedIndex
        var target = current + rowDelta * columns + columnDelta
        let last = collection.items.count - 1
        if rowDelta > 0, target > last, current / columns < last / columns {
            target = last
        }
        guard collection.items.indices.contains(target), target != current else { return }
        selectPortableItem(at: target)
    }

    func selectLibraryItem(at index: Int, modifiers: LibrarySelectionModel.Modifiers = []) {
        collection.select(at: index, modifiers: modifiers)
    }

    /// Opens an explicitly requested photo wherever the browsing query puts it. Resolution is by
    /// durable ID, never by the window or the query order:
    ///
    /// - A photo in the loaded window opens directly.
    /// - A photo the query matches but the window does not hold faults its page in.
    /// - A photo the index holds but the query excludes clears the library filters (sort is kept),
    ///   so the photo is in the grid and selected. The clear is explicit in the filter state, and a
    ///   filter change alone never declines the open: only a newer user selection does.
    /// - A photo the index lacks is checked against package membership off the main actor. Only a
    ///   member repairs the disposable index, also off the main actor.
    ///
    /// Every deferred step is fenced to the selection revision the request started under: a newer
    /// user selection declines the open, and the repaired index stays published regardless.
    func openPortableAsset(_ assetID: PortablePhotoAssetID, allowIndexRebuild: Bool = true) {
        guard let destination else { return }
        guard let library else {
            destination.setLibraryStatusMessage("The library package is not open.")
            return
        }
        library.select(assetID, additive: false)
        let revision = library.portableSelectionRevision
        if let item = loadedItem(for: assetID) {
            openLoadedItem(item, assetID: assetID, library: library)
            return
        }

        let query = destination.portableQuery
        guard library.hasPreparedOrdering(for: query, pageIndex: 0) else {
            // The index was replaced since the window loaded: locate the asset against an
            // ordering prepared off the main actor rather than sorting here.
            openWhenPrepared(assetID, revision: revision, allowIndexRebuild: allowIndexRebuild)
            return
        }
        if let pageIndex = library.pageIndex(of: assetID, query: query) {
            guard let window = try? library.browsingWindow(pageIndex: pageIndex, query: query) else {
                reportUnavailable()
                return
            }
            collection.loadPortableWindow(
                assets: window.assets, totalCount: window.totalCount,
                pageIndex: pageIndex, pageSize: window.pageSize, query: query
            )
            syncPortableSelection()
            if let item = loadedItem(for: assetID) {
                openLoadedItem(item, assetID: assetID, library: library)
            } else {
                reportUnavailable()
            }
            return
        }

        // The query excludes the photo, or the index no longer holds it.
        guard library.indexContains(assetID) else {
            guard allowIndexRebuild else {
                reportUnavailable()
                return
            }
            repairIndexAndOpen(assetID, revision: revision, library: library)
            return
        }
        guard query.hasActiveFilters else {
            reportUnavailable()
            return
        }
        clearPortableFilters()
        openWhenPrepared(assetID, revision: revision, allowIndexRebuild: allowIndexRebuild)
    }

    private func loadedItem(for assetID: PortablePhotoAssetID) -> ImageCollection.Item? {
        collection.items.first { $0.asset.source.portableIdentity.assetID == assetID }
    }

    private func openLoadedItem(
        _ item: ImageCollection.Item, assetID: PortablePhotoAssetID, library: any LibraryBrowsingProviding
    ) {
        guard let destination else { return }
        if let url = try? library.resolveEmbeddedSourceURL(for: assetID) {
            destination.openPortableLibraryAsset(url: url, assetID: item.id)
        } else if let url = item.url {
            destination.openPortableLibraryAsset(url: url, assetID: item.id)
        } else {
            reportUnavailable()
        }
    }

    private func reportUnavailable() {
        destination?.setLibraryStatusMessage("The imported photo is not available in the package index.")
    }

    /// Opens `assetID` once the destination query's ordering is cached. A query change while it
    /// prepares re-prepares the newer query, and a newer user selection than `revision` declines it.
    private func openWhenPrepared(
        _ assetID: PortablePhotoAssetID, revision: UInt64, allowIndexRebuild: Bool
    ) {
        guard let library else { return }
        assetOpenTask?.cancel()
        let pendingIndexUpdate = indexUpdateTask
        assetOpenTask = Task { [weak self] in
            // A synchronous import callback may already have queued the same generation's reload.
            // Let it install the shared ordering, and any query change publication, before opening.
            await pendingIndexUpdate?.value
            guard let self else { return }
            await self.waitForQueryPreparation()
            while !Task.isCancelled {
                guard let query = self.destination?.portableQuery else { return }
                if !library.hasPreparedOrdering(for: query, pageIndex: 0) {
                    await library.prepareOrdering(query: query)
                    continue
                }
                guard self.destination?.portableQuery == query else { continue }
                guard !Task.isCancelled, library.portableSelectionRevision == revision else { return }
                self.openPortableAsset(assetID, allowIndexRebuild: allowIndexRebuild)
                return
            }
        }
    }

    /// The published index lacks a photo the user asked to open. Package membership decides whether
    /// the photo exists. A member repairs the disposable index off the main actor, publishes the
    /// repaired window for the current query, and opens the photo unless the user selected something
    /// else meanwhile. The repaired index is kept either way.
    private func repairIndexAndOpen(
        _ assetID: PortablePhotoAssetID, revision: UInt64, library: any LibraryBrowsingProviding
    ) {
        assetOpenTask?.cancel()
        assetOpenTask = Task { [weak self] in
            guard let self else { return }
            guard await library.packageContainsMember(assetID) else {
                if !Task.isCancelled, library.portableSelectionRevision == revision {
                    self.reportUnavailable()
                }
                return
            }
            do {
                try await library.rebuildIndexOffMain()
            } catch {
                self.destination?.presentLibraryError(
                    "The library index could not be refreshed: \(error.localizedDescription)")
                return
            }
            while !Task.isCancelled, let query = self.destination?.portableQuery {
                await library.prepareOrdering(query: query)
                guard self.destination?.portableQuery == query else { continue }
                do {
                    try self.reloadPortableWindow(pageIndex: 0)
                } catch {
                    // The repaired index is kept, and the open below reads the photo's own page.
                    self.destination?.presentLibraryError(
                        "The library index could not be refreshed: \(error.localizedDescription)")
                }
                guard !Task.isCancelled, library.portableSelectionRevision == revision else { return }
                self.openPortableAsset(assetID, allowIndexRebuild: false)
                return
            }
        }
    }

    func requestDeleteSelectedLibraryItems() {
        guard let destination, destination.isLibraryGridShowing else { return }
        let candidates = deletionCandidates()
        guard !candidates.isEmpty else {
            destination.setLibraryStatusMessage("Select at least one photo to remove")
            return
        }
        destination.libraryDeletionConfirmation = LibraryDeletionConfirmation(candidates: candidates)
    }

    /// The deletion targets: loaded selected rows plus package-selected photos outside the loaded
    /// window, resolved from the index in bounded chunks without reading any original.
    func deletionCandidates() -> [ImageCollection.DeletionCandidate] {
        var candidates = collection.deletionCandidates
        let unloadedIDs = collection.unloadedSelectedPortableIDs
        guard let library, !unloadedIDs.isEmpty else { return candidates }
        let unresolved = library.forEachBrowsingAssetChunk(forIDs: unloadedIDs) { assets in
            candidates += assets.map {
                ImageCollection.DeletionCandidate(
                    id: $0.id, displayName: $0.displayName, url: $0.url, sourceKind: .managed,
                    portableIdentity: $0.source.portableIdentity)
            }
        }
        if !unresolved.isEmpty {
            destination?.presentLibraryError(
                LibraryBrowsingCoordinator.unresolvedSelectionMessage(count: unresolved.count, action: "removal"))
        }
        return candidates
    }

    /// User-facing description of selected photos a bulk action could not resolve.
    static func unresolvedSelectionMessage(count: Int, action: String) -> String {
        let photos = count == 1 ? "1 selected photo" : "\(count) selected photos"
        return "Kromora could not read \(photos) from the library index, so \(action) did not include them."
    }


    func confirmDeleteSelectedLibraryItems() {
        guard let destination, let confirmation = destination.libraryDeletionConfirmation else {
            return
        }
        destination.libraryDeletionConfirmation = nil
        Task { @MainActor [weak destination] in
            _ = await destination?.deleteLibraryItems(confirmation.candidates)
        }
    }

    func syncPortableSelection() {
        guard let library else { return }
        collection.syncPortableSelection(
            selectedIDs: library.portableSelectedIDs, activeID: library.portableActiveID
        )
        scheduleLaunchHintsIfVisible()
    }

    @discardableResult
    func setFocusedFlag(_ flag: PhotoFlag, advance: Bool = false) -> Bool {
        let unloaded = collection.unloadedSelectedPortableIDs
        let targetCount = collection.cullingTargetIDs.count + unloaded.count
        let name = collection.selectedItem?.displayName
        let previousIndex = collection.selectedIndex
        let loadedChanged = collection.setFlagForSelection(flag, advance: advance)
        let unloadedResult = persistUnloadedLibraryState(
            unloaded, joiningLoadedChange: loadedChanged
        ) { _ in (nil, flag) }
        let changed = loadedChanged || unloadedResult.changed
        if loadedChanged { persistPortableLibraryStateIfNeeded() }
        // A partial result already raised an error; a success message would contradict it.
        if changed, unloadedResult.unresolvedCount == 0 {
            let outcome = flag == .pick ? "Picked" : flag == .reject ? "Rejected" : "Flag cleared"
            if targetCount > 1 {
                destination?.setLibraryStatusMessage("\(targetCount) photos: \(outcome)")
            } else if let name {
                destination?.setLibraryStatusMessage("\(name): \(outcome)")
            }
        }
        if advance, destination?.isLibraryGridShowing == false,
           collection.selectedIndex != previousIndex {
            destination?.selectCollectionImage(at: collection.selectedIndex)
        }
        return changed
    }

    @discardableResult
    func setFocusedRating(_ rating: Int) -> Bool {
        let unloaded = collection.unloadedSelectedPortableIDs
        let targetCount = collection.cullingTargetIDs.count + unloaded.count
        let loadedChanged = collection.setRatingForSelection(rating)
        let clamped = min(max(rating, 0), 5)
        let unloadedResult = persistUnloadedLibraryState(
            unloaded, joiningLoadedChange: loadedChanged
        ) { _ in (clamped, nil) }
        let changed = loadedChanged || unloadedResult.changed
        if loadedChanged { persistPortableLibraryStateIfNeeded() }
        // A partial result already raised an error; a success message would contradict it.
        if changed, unloadedResult.unresolvedCount == 0 {
            let outcome = rating == 0 ? "Rating cleared" : "Rated \(rating) stars"
            if targetCount > 1 {
                destination?.setLibraryStatusMessage("\(targetCount) photos: \(outcome)")
            } else if let item = collection.selectedItem {
                destination?.setLibraryStatusMessage("\(item.displayName): \(outcome)")
            }
        }
        return changed
    }

    @discardableResult
    func undoCullingChange() -> Bool {
        let changed = collection.undoLastCullingChange()
        guard changed else { return false }
        persistPortableLibraryStateIfNeeded()
        restoreUnloadedLibraryState(collection.lastUndoneUnloadedChanges)
        return true
    }

    private func restoreUnloadedLibraryState(_ changes: [ImageCollection.UnloadedCullingChange]) {
        guard let library, !changes.isEmpty else { return }
        let size = type(of: library).bulkSelectionChunkSize
        for start in stride(from: 0, to: changes.count, by: size) {
            let updates = changes[start..<min(changes.count, start + size)].map {
                PortableLibrarySession.LibraryStateUpdate(
                    assetID: $0.assetID, rating: $0.rating, flag: $0.flag
                )
            }
            library.enqueueLibraryStateUpdates(updates) { [weak self] error in
                self?.destination?.presentLibraryError(
                    "Kromora could not update the library catalog: \(error.localizedDescription)"
                )
            }
        }
    }

    /// Apply a culling change to selected photos that have no loaded row. Their current rating and
    /// flag come from the index summary, one bounded chunk at a time; only photos whose value
    /// changes are queued. They go through the same coalesced, off-main write and failure handler
    /// as loaded rows. Their previous state joins the action's undo group.
    private func persistUnloadedLibraryState(
        _ ids: [PortablePhotoAssetID], joiningLoadedChange: Bool, newValue: (PhotoAsset) -> (rating: Int?, flag: PhotoFlag?)
    ) -> (changed: Bool, unresolvedCount: Int) {
        guard let library, !ids.isEmpty else { return (false, 0) }
        var changed = false
        var joining = joiningLoadedChange
        let unresolved = library.forEachBrowsingAssetChunk(forIDs: ids) { assets in
            var undo: [ImageCollection.UnloadedCullingChange] = []
            let updates = assets.compactMap { asset -> PortableLibrarySession.LibraryStateUpdate? in
                let assetID = asset.source.portableIdentity.assetID
                // The index summary lags queued writes; merge with the newest known state.
                let queued = library.newestLibraryState(for: assetID)
                let currentRating = queued?.rating ?? asset.rating
                let currentFlag = queued?.flag ?? asset.flag
                let value = newValue(asset)
                let rating = value.rating ?? currentRating
                let flag = value.flag ?? currentFlag
                guard rating != currentRating || flag != currentFlag else { return nil }
                undo.append(.init(assetID: assetID, rating: currentRating, flag: currentFlag))
                return .init(assetID: assetID, rating: rating, flag: flag)
            }
            guard !updates.isEmpty else { return }
            changed = true
            collection.recordUnloadedCullingChanges(undo, joiningLoadedChange: joining)
            joining = true
            library.enqueueLibraryStateUpdates(updates) { [weak self] error in
                self?.destination?.presentLibraryError(
                    "Kromora could not update the library catalog: \(error.localizedDescription)"
                )
            }
        }
        if !unresolved.isEmpty {
            destination?.presentLibraryError(
                Self.unresolvedSelectionMessage(count: unresolved.count, action: "this change"))
        }
        return (changed, unresolved.count)
    }

    private func persistPortableLibraryStateIfNeeded() {
        guard let library else { return }
        let ids = collection.lastCullingAssetIDs
        guard !ids.isEmpty else { return }
        let wanted = Set(ids)
        var itemsByID: [PhotoAssetID: ImageCollection.Item] = [:]
        for item in collection.items where wanted.contains(item.id) { itemsByID[item.id] = item }
        let updates = ids.compactMap { id -> PortableLibrarySession.LibraryStateUpdate? in
            guard let item = itemsByID[id] else { return nil }
            return .init(
                assetID: item.asset.source.portableIdentity.assetID,
                rating: item.asset.rating, flag: item.asset.flag
            )
        }
        library.enqueueLibraryStateUpdates(updates) { [weak self] error in
            self?.destination?.presentLibraryError(
                "Kromora could not update the library catalog: \(error.localizedDescription)"
            )
        }
    }

    private static func portableID(for photoID: PhotoAssetID) -> PortablePhotoAssetID? {
        let prefix = "portable:"
        guard photoID.raw.hasPrefix(prefix),
            let uuid = UUID(uuidString: String(photoID.raw.dropFirst(prefix.count)))
        else { return nil }
        return PortablePhotoAssetID(uuid: uuid)
    }
}
