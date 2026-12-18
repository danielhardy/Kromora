import Foundation
import os

/// The fields that can be ordered by the library index.  These fields intentionally mirror the
/// denormalised membership summary rather than the asset record or an edit sidecar.
enum LibraryQuerySortKey: String, Codable, CaseIterable, Sendable {
    case displayName
    case captureDate
    case rating
    case flag
    case label
    case camera
    case lens
    case assetRevision
    case assetID
}

enum LibraryQuerySortDirection: String, Codable, Sendable {
    case ascending
    case descending

    var reversed: Self {
        self == .ascending ? .descending : .ascending
    }
}

struct LibraryQuerySort: Codable, Equatable, Hashable, Sendable {
    var key: LibraryQuerySortKey
    var direction: LibraryQuerySortDirection

    init(
        key: LibraryQuerySortKey = .displayName,
        direction: LibraryQuerySortDirection = .ascending
    ) {
        self.key = key
        self.direction = direction
    }

    static let displayNameAscending = Self()
    static let captureDateDescending = Self(key: .captureDate, direction: .descending)
    static let ratingDescending = Self(key: .rating, direction: .descending)
}

/// One live membership value copied into the local query projection.  It is deliberately not an
/// asset record: the projection is safe to rebuild or delete and contains no original, edit, or
/// thumbnail bytes.
struct LibraryIndexEntry: Codable, Equatable, Hashable, Sendable, Identifiable {
    let assetID: PortablePhotoAssetID
    let recordPath: String
    let addedRevision: UInt64
    let deletedRevision: UInt64?
    let summary: PortablePackageAssetSummary

    var id: PortablePhotoAssetID { assetID }

    init(
        assetID: PortablePhotoAssetID,
        recordPath: String,
        addedRevision: UInt64 = 0,
        deletedRevision: UInt64? = nil,
        summary: PortablePackageAssetSummary
    ) {
        self.assetID = assetID
        self.recordPath = recordPath
        self.addedRevision = addedRevision
        self.deletedRevision = deletedRevision
        self.summary = summary
    }

    init(from membership: PortablePackageMembershipEntry) {
        assetID = membership.assetID
        recordPath = membership.recordPath
        addedRevision = membership.addedRevision
        deletedRevision = membership.deletedRevision
        summary = membership.summary
    }
}

/// The small canonical-to-projection change set emitted by a package transaction.  Import and
/// trash operations can update the disposable index without reopening every membership shard.
struct LibraryIndexDelta: Equatable, Sendable {
    let upserts: [LibraryIndexEntry]
    let removals: [PortablePhotoAssetID]
    /// Narrow presentation-only updates that must not replace unrelated summary fields.
    let presentedAspectRatioUpdates: [PortablePhotoAssetID: Double]

    static let empty = Self(upserts: [], removals: [], presentedAspectRatioUpdates: [:])

    init(
        upserts: [LibraryIndexEntry] = [],
        removals: [PortablePhotoAssetID] = [],
        presentedAspectRatioUpdates: [PortablePhotoAssetID: Double] = [:]
    ) {
        self.upserts = upserts
        self.removals = removals
        self.presentedAspectRatioUpdates = presentedAspectRatioUpdates
    }

    func merging(_ other: Self) -> Self {
        var upsertsByID = Dictionary(upserts.map { ($0.assetID, $0) }, uniquingKeysWith: { _, newest in newest })
        var removalsByID = Set(removals)
        for assetID in other.removals {
            upsertsByID.removeValue(forKey: assetID)
            removalsByID.insert(assetID)
        }
        for entry in other.upserts {
            removalsByID.remove(entry.assetID)
            upsertsByID[entry.assetID] = entry
        }
        var ratioUpdates = presentedAspectRatioUpdates
        for assetID in other.removals { ratioUpdates.removeValue(forKey: assetID) }
        for entry in other.upserts { ratioUpdates.removeValue(forKey: entry.assetID) }
        ratioUpdates.merge(other.presentedAspectRatioUpdates) { _, newest in newest }
        return Self(
            upserts: Array(upsertsByID.values), removals: Array(removalsByID),
            presentedAspectRatioUpdates: ratioUpdates
        )
    }
}

/// A local, rebuildable projection of package membership shards.
///
/// The package remains canonical.  This value contains only the fields needed to browse a
/// library, so a query never has to open `Assets/**/asset.json`, an XMP packet, an original, or a
/// thumbnail.  The projection is kept independent from package storage so the future index
/// rebuild/maintenance ticket can choose its on-disk location without changing query semantics.
struct LibraryIndexProjection: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    let schemaVersion: Int
    let libraryID: UUID
    /// Sorted by asset ID; the ordered array remains the paging authority.
    let entries: [LibraryIndexEntry]
    /// Asset ID -> position in `entries`, built once with the validated entries so every lookup
    /// and selection check is O(1). Not encoded: it is derived from `entries`.
    private let positions: [PortablePhotoAssetID: Int]

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, libraryID, entries
    }

    init(libraryID: UUID, entries: [LibraryIndexEntry]) throws {
        schemaVersion = Self.currentSchemaVersion
        self.libraryID = libraryID
        (self.entries, positions) = try Self.validated(entries)
    }

    /// Wraps entries that already passed `validated` and are sorted by asset ID. Only the
    /// projection's own removal path may use it, because it cannot re-check the invariants.
    private init(libraryID: UUID, validatedSortedEntries entries: [LibraryIndexEntry]) {
        schemaVersion = Self.currentSchemaVersion
        self.libraryID = libraryID
        self.entries = entries
        positions = Self.positions(of: entries)
    }

    /// Decodes the stored fields and derives the lookup map. The decoded schema version is kept
    /// so `load(from:)` can still reject an unsupported index.
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        libraryID = try container.decode(UUID.self, forKey: .libraryID)
        (entries, positions) = try Self.validated(
            try container.decode([LibraryIndexEntry].self, forKey: .entries))
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.schemaVersion == rhs.schemaVersion && lhs.libraryID == rhs.libraryID
            && lhs.entries == rhs.entries
    }

    /// Rebuild the projection from the package's membership summaries only.
    init(package: PortableLibraryPackage) throws {
        try self.init(
            libraryID: package.manifest.libraryID, entries: Self.readEntries(from: package))
    }

    /// Applies a transaction's membership delta while retaining the projection's current
    /// contents. This deliberately does not touch the package, so callers can publish the
    /// in-memory query state immediately and coalesce the durable index write separately.
    func applying(_ delta: LibraryIndexDelta) throws -> Self {
        if delta.upserts.isEmpty, delta.presentedAspectRatioUpdates.isEmpty {
            return removing(delta.removals)
        }
        var entries = Dictionary(uniqueKeysWithValues: entries.map { ($0.assetID, $0) })
        for assetID in delta.removals {
            entries.removeValue(forKey: assetID)
        }
        for entry in delta.upserts {
            entries[entry.assetID] = entry
        }
        for (assetID, ratio) in delta.presentedAspectRatioUpdates {
            guard let entry = entries[assetID], entry.deletedRevision == nil else { continue }
            var summary = entry.summary
            summary.presentedAspectRatio = ratio
            entries[assetID] = LibraryIndexEntry(
                assetID: entry.assetID, recordPath: entry.recordPath,
                addedRevision: entry.addedRevision, deletedRevision: entry.deletedRevision,
                summary: summary
            )
        }
        return try Self(libraryID: libraryID, entries: Array(entries.values))
    }

    /// The projection without `assetIDs`. Removing entries keeps the array sorted and every entry
    /// already valid, so this filters the existing array instead of re-validating and re-sorting
    /// every remaining entry. Absent IDs are ignored; an unchanged projection is returned as is.
    func removing(_ assetIDs: [PortablePhotoAssetID]) -> Self {
        let removed = Set(assetIDs)
        let kept = entries.filter { !removed.contains($0.assetID) }
        guard kept.count != entries.count else { return self }
        return Self(libraryID: libraryID, validatedSortedEntries: kept)
    }

    /// Rebuilds the local projection from membership shards and atomically publishes it.
    ///
    /// The first progress callback is emitted once a complete page of summaries is available.
    /// That page is intentionally a usable partial projection; the final callback contains the
    /// complete projection after it has been written. No asset record, original, thumbnail, or
    /// XMP file is opened by this operation.
    static func rebuild(
        from package: PortableLibraryPackage,
        to indexURL: URL,
        pageSize: Int = 500,
        progress: (@Sendable (LibraryIndexRebuildProgress) async -> Void)? = nil
    ) async throws -> Self {
        let effectivePageSize = max(1, pageSize)
        var entries: [LibraryIndexEntry] = []
        var publishedFirstPage = false

        for (offset, shard) in PortableLibraryPackage.allShards.enumerated() {
            try Task.checkCancellation()
            let membership = try package.readMembershipShard(shard)
            entries.append(
                contentsOf: membership.entries
                .filter { !$0.isTombstone }
                .map(LibraryIndexEntry.init(from:)))

            guard !publishedFirstPage, entries.count >= effectivePageSize else { continue }
            let partial = try Self(libraryID: package.manifest.libraryID, entries: entries)
            let controller = LibraryQueryController(index: partial, pageSize: effectivePageSize)
            await progress?(
                .init(
                projection: partial,
                page: controller.page(at: 0),
                shardsRead: offset + 1,
                totalShards: PortableLibraryPackage.allShards.count,
                isComplete: false
            ))
            publishedFirstPage = true
        }

        let projection = try Self(libraryID: package.manifest.libraryID, entries: entries)
        try projection.write(to: indexURL)
        let controller = LibraryQueryController(index: projection, pageSize: effectivePageSize)
        await progress?(
            .init(
            projection: projection,
            page: controller.page(at: 0),
            shardsRead: PortableLibraryPackage.allShards.count,
            totalShards: PortableLibraryPackage.allShards.count,
            isComplete: true
        ))
        return projection
    }

    var count: Int { entries.count }

    func entry(for assetID: PortablePhotoAssetID) -> LibraryIndexEntry? {
        positions[assetID].map { entries[$0] }
    }

    func contains(_ assetID: PortablePhotoAssetID) -> Bool {
        positions[assetID] != nil
    }

    /// Store/load are intentionally small conveniences for a future application-support index.
    /// Losing this file is always recoverable by calling `init(package:)`.
    func write(to url: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }

    static func load(from url: URL) throws -> Self {
        let decoder = JSONDecoder()
        let value = try decoder.decode(Self.self, from: Data(contentsOf: url))
        guard value.schemaVersion == Self.currentSchemaVersion else {
            throw LibraryQueryError.invalidIndex(
                "unsupported schema version \(value.schemaVersion)")
        }
        // Decoding already validates, sorts, and builds the derived lookup map. Reconstructing
        // the projection here would allocate and validate the same map a second time.
        return value
    }

    func validated(for package: PortableLibraryPackage) throws -> Self {
        guard libraryID == package.manifest.libraryID else {
            throw LibraryQueryError.invalidIndex("library ID does not match the package")
        }
        // The projection is immutable and every initializer validates its entries, so the
        // package check is the only additional validation needed here.
        return self
    }

    /// Reconcile the projection against the canonical membership summaries. The package is
    /// authoritative: live members missing from the index are added (an index write lost after a
    /// committed import), indexed assets that are tombstoned or absent from membership are
    /// dropped, and the denormalized source identity is repaired. It is a shard-only pass that
    /// never opens asset records, and it leaves all other disposable index fields alone.
    func reconcilingMembership(with package: PortableLibraryPackage) throws -> Self {
        guard libraryID == package.manifest.libraryID else {
            throw LibraryQueryError.invalidIndex("library ID does not match the package")
        }
        let indexed = Dictionary(entries.map { ($0.assetID, $0) }, uniquingKeysWith: { first, _ in first })
        var reconciled: [LibraryIndexEntry] = []
        reconciled.reserveCapacity(entries.count)
        for shardName in PortableLibraryPackage.allShards {
            let shard = try package.readMembershipShard(shardName)
            for membership in shard.entries where !membership.isTombstone {
                guard let existing = indexed[membership.assetID] else {
                    reconciled.append(LibraryIndexEntry(from: membership))
                    continue
                }
                var updated = existing.summary
                updated.sourceFingerprint = membership.summary.sourceFingerprint
                // The capture-metadata backfill may have run in another process (or an earlier
                // build) and committed to the package after this index was written. The index is
                // only a projection, so adopt what the package has and the index still lacks.
                if PortableLibraryPackage.needsCaptureMetadata(updated),
                   !PortableLibraryPackage.needsCaptureMetadata(membership.summary) {
                    let source = membership.summary
                    updated.captureSettings = updated.captureSettings ?? source.captureSettings
                    updated.coarseLocation = updated.coarseLocation ?? source.coarseLocation
                    updated.captureDateISO = updated.captureDateISO ?? source.captureDateISO
                    if updated.cameraModel == nil {
                        updated.cameraMake = source.cameraMake
                        updated.cameraModel = source.cameraModel
                        updated.lens = source.lens
                    }
                }
                guard updated != existing.summary else {
                    reconciled.append(existing)
                    continue
                }
                reconciled.append(LibraryIndexEntry(
                    assetID: existing.assetID, recordPath: existing.recordPath,
                    addedRevision: existing.addedRevision, deletedRevision: existing.deletedRevision,
                    summary: updated
                ))
            }
        }
        let candidate = try Self(libraryID: libraryID, entries: reconciled)
        return candidate.entries == entries ? self : candidate
    }

    private static func readEntries(from package: PortableLibraryPackage) throws
        -> [LibraryIndexEntry]
    {
        var entries: [LibraryIndexEntry] = []
        for shard in PortableLibraryPackage.allShards {
            let membership = try package.readMembershipShard(shard)
            entries.append(
                contentsOf: membership.entries
                .filter { !$0.isTombstone }
                .map(LibraryIndexEntry.init(from:)))
        }
        return entries
    }

    private static func validated(_ entries: [LibraryIndexEntry]) throws
        -> ([LibraryIndexEntry], [PortablePhotoAssetID: Int])
    {
        var ids = Set<PortablePhotoAssetID>(minimumCapacity: entries.count)
        for entry in entries {
            guard ids.insert(entry.assetID).inserted else {
                throw LibraryQueryError.duplicateAsset(entry.assetID.raw)
            }
            let expectedPath =
                "Assets/\(PortableLibraryPackage.shard(for: entry.assetID))/\(entry.assetID.raw)/asset.json"
            guard entry.recordPath == expectedPath else {
                throw LibraryQueryError.invalidIndex(
                    "record path does not match asset \(entry.assetID)")
            }
        }
        let sorted = entries.sorted { $0.assetID.raw < $1.assetID.raw }
        return (sorted, positions(of: sorted))
    }

    private static func positions(of sorted: [LibraryIndexEntry]) -> [PortablePhotoAssetID: Int] {
        var positions = [PortablePhotoAssetID: Int](minimumCapacity: sorted.count)
        for (position, entry) in sorted.enumerated() { positions[entry.assetID] = position }
        return positions
    }
}

enum LibraryQueryError: Error, Equatable, CustomStringConvertible {
    case invalidIndex(String)
    case duplicateAsset(String)

    var description: String {
        switch self {
        case .invalidIndex(let message): "Invalid library index: \(message)"
        case .duplicateAsset(let assetID): "Library index contains duplicate asset \(assetID)"
        }
    }
}

/// A snapshot published during a cold index rebuild. The first snapshot is deliberately allowed
/// to be partial so a caller can paint the first page while the remaining membership shards are
/// still being read.
struct LibraryIndexRebuildProgress: Sendable {
    let projection: LibraryIndexProjection
    let page: LibraryQueryPage
    let shardsRead: Int
    let totalShards: Int
    let isComplete: Bool
}

/// The source selected while opening a query session. A rebuilt session publishes its first page
/// as soon as the first page of membership summaries has been collected.
enum LibraryIndexOpenSource: Sendable, Equatable {
    case warm
    case rebuilt
}

/// The query-facing lifecycle for a package index.
///
/// A warm session reads one local index file and never touches package contents. A cold session
/// starts a shard-only rebuild, publishes its first page through `firstPage()`, and updates the
/// session to the complete projection when `waitForRebuild()` finishes. The actor keeps the
/// controller and its UUID selection state coherent while those updates arrive.
actor LibraryIndexSession {
    private var controller: LibraryQueryController
    private let indexURL: URL
    private let initialQuery: LibraryQuery
    private(set) var source: LibraryIndexOpenSource
    private var rebuildTask: Task<LibraryIndexProjection, Error>?
    private var firstPublishedPage: LibraryQueryPage?
    private var firstPageWaiters: [CheckedContinuation<LibraryQueryPage, Error>] = []
    private var rebuildError: Error?

    private init(
        controller: LibraryQueryController,
        indexURL: URL,
        query: LibraryQuery,
        source: LibraryIndexOpenSource,
        initialPage: LibraryQueryPage? = nil
    ) {
        self.controller = controller
        self.indexURL = indexURL
        self.initialQuery = query
        self.source = source
        self.firstPublishedPage = initialPage
    }

    /// Opens the local index when valid, otherwise starts an automatic shard-only rebuild.
    ///
    /// The method waits only until the first page is available on the cold path. The rebuild task
    /// remains owned by this session and can be awaited explicitly, or can continue while the UI
    /// uses `page(at:query:)`.
    static func open(
        package: PortableLibraryPackage,
        indexURL: URL,
        pageSize: Int = 500,
        query: LibraryQuery = .all
    ) async throws -> Self {
        if let loaded = try? LibraryIndexProjection.load(from: indexURL),
            let valid = try? loaded.validated(for: package)
        {
            let controller = LibraryQueryController(index: valid, pageSize: pageSize)
            return Self(
                controller: controller,
                indexURL: indexURL,
                query: query,
                source: .warm,
                initialPage: controller.page(at: 0, query: query)
            )
        }

        let empty = try LibraryIndexProjection(libraryID: package.manifest.libraryID, entries: [])
        let session = Self(
            controller: LibraryQueryController(index: empty, pageSize: pageSize),
            indexURL: indexURL,
            query: query,
            source: .rebuilt
        )
        let task = Task { [session] in
            do {
                return try await LibraryIndexProjection.rebuild(
                    from: package,
                    to: indexURL,
                    pageSize: pageSize,
                    progress: { progress in await session.apply(progress) }
                )
            } catch {
                await session.failRebuild(error)
                throw error
            }
        }
        await session.install(task)
        _ = try await session.waitForFirstPage()
        return session
    }

    /// The default local index location used by the application-support projection.
    static func defaultIndexURL(for libraryID: UUID, applicationSupportURL: URL? = nil) -> URL {
        if let applicationSupportURL {
            return
                applicationSupportURL
                .appendingPathComponent("Kromora/Indexes", isDirectory: true)
                .appendingPathComponent(libraryID.uuidString.lowercased(), isDirectory: true)
                .appendingPathComponent("LibraryIndex.store")
        }
        return KromoraStorage.indexURL(for: libraryID)
    }

    var isRebuilding: Bool { rebuildTask != nil }

    func page(at pageIndex: Int, query: LibraryQuery = .all) -> LibraryQueryPage {
        controller.page(at: pageIndex, query: query)
    }

    func firstPage() async throws -> LibraryQueryPage {
        try await waitForFirstPage()
    }

    /// Waits for the final projection, preserving any first page already visible to the caller.
    @discardableResult
    func waitForRebuild() async throws -> LibraryIndexProjection {
        guard let rebuildTask else { return controller.index }
        return try await rebuildTask.value
    }

    func currentController() -> LibraryQueryController {
        controller
    }

    private func install(_ task: Task<LibraryIndexProjection, Error>) {
        rebuildTask = task
    }

    private func waitForFirstPage() async throws -> LibraryQueryPage {
        if let firstPublishedPage { return firstPublishedPage }
        if let rebuildError { throw rebuildError }
        return try await withCheckedThrowingContinuation { continuation in
            firstPageWaiters.append(continuation)
        }
    }

    private func apply(_ progress: LibraryIndexRebuildProgress) {
        let selectedIDs = controller.selectedIDs
        let activeID = controller.activeID
        controller = LibraryQueryController(
            index: progress.projection,
            pageSize: controller.pageSize,
            selectedAssetIDs: selectedIDs,
            activeAssetID: activeID
        )
        if firstPublishedPage == nil {
            firstPublishedPage = controller.page(at: 0, query: initialQuery)
            let waiters = firstPageWaiters
            firstPageWaiters.removeAll()
            for waiter in waiters {
                waiter.resume(returning: firstPublishedPage!)
            }
        }
        if progress.isComplete { rebuildTask = nil }
    }

    private func failRebuild(_ error: Error) {
        rebuildError = error
        rebuildTask = nil
        let waiters = firstPageWaiters
        firstPageWaiters.removeAll()
        for waiter in waiters {
            waiter.resume(throwing: error)
        }
    }
}

struct LibraryQuery: Codable, Equatable, Sendable {
    var filter: LibraryFilter
    var searchText: String?
    var sort: LibraryQuerySort
    var facets: LibraryFacetSelection

    init(
        filter: LibraryFilter = .all,
        searchText: String? = nil,
        sort: LibraryQuerySort = .init(),
        facets: LibraryFacetSelection = .none
    ) {
        self.filter = filter
        self.searchText = searchText?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.sort = sort
        self.facets = facets
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        filter = try container.decode(LibraryFilter.self, forKey: .filter)
        searchText = try container.decodeIfPresent(String.self, forKey: .searchText)
        sort = try container.decode(LibraryQuerySort.self, forKey: .sort)
        facets = try container.decodeIfPresent(LibraryFacetSelection.self, forKey: .facets) ?? .none
    }

    static let all = Self()

    /// True when any filter dimension (flag, rating, metadata facets, search text) narrows the
    /// query. Sort is ordering, not filtering, so it never counts.
    var hasActiveFilters: Bool {
        filter.isFiltered || facets.isActive || searchText?.isEmpty == false
    }

    /// Human-readable descriptions of each active filter, in a stable order: flag, rating,
    /// cameras, lenses, locations, ranges, then search text.
    var activeFilterDescriptions: [String] {
        var parts: [String] = []
        if filter.flag != .all { parts.append(filter.flag.title) }
        if filter.rating != .any { parts.append(filter.rating.title) }
        parts.append(contentsOf: facets.cameras.sorted())
        parts.append(contentsOf: facets.lenses.sorted())
        parts.append(contentsOf: facets.locations.sorted())
        for facet in LibraryRangeFacet.allCases {
            if let range = facets.range(for: facet) { parts.append(facet.describe(range)) }
        }
        if let text = searchText, !text.isEmpty { parts.append("“\(text)”") }
        return parts
    }

    /// The same query with every filter reset; sort is preserved.
    func clearingFilters() -> LibraryQuery {
        LibraryQuery(sort: sort)
    }
}

/// A value summary returned by a paged query.  `isSelected` is computed from UUID state at query
/// time, so the same asset remains selected when filtering or sorting changes its page position.
struct LibraryQueryItem: Codable, Equatable, Sendable, Identifiable {
    let assetID: PortablePhotoAssetID
    let recordPath: String
    let summary: PortablePackageAssetSummary
    let isSelected: Bool

    var id: PortablePhotoAssetID { assetID }
    var displayName: String { summary.displayName }
    var aspectRatio: Double { summary.aspectRatio ?? 4.0 / 3.0 }
}

struct LibraryQueryPage: Codable, Equatable, Sendable {
    let pageIndex: Int
    let pageSize: Int
    let totalCount: Int
    let items: [LibraryQueryItem]

    var isEmpty: Bool { items.isEmpty }
    var hasNextPage: Bool { (pageIndex + 1) * pageSize < totalCount }
    var selectedIDs: Set<PortablePhotoAssetID> {
        Set(items.filter(\.isSelected).map(\.assetID))
    }
}

/// One filtered and sorted result with a position map, built together so a lookup never rescans.
private struct QueryOrdering: Sendable {
    let query: LibraryQuery
    let entries: [LibraryIndexEntry]
    let positions: [PortablePhotoAssetID: Int]

    init(query: LibraryQuery, entries: [LibraryIndexEntry]) {
        self.query = query
        self.entries = entries
        self.positions = Dictionary(
            uniqueKeysWithValues: entries.enumerated().map { ($1.assetID, $0) })
    }
}

/// Holds the ordered result of the most recent query for one index generation.
///
/// The lock guards bookkeeping only: it reads or swaps the current `QueryOrdering` and never
/// spans a filter or sort. A miss builds with the lock released, so a foreground reader of the
/// cached query is never queued behind another copy's build (the idle planner shares this cache).
/// Two callers that miss on the same query may both build; the results are identical, and the
/// second install replaces the first.
private final class OrderedEntriesCache: Sendable {
    private struct State {
        var current: QueryOrdering?
        var buildCount = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var buildCount: Int { state.withLock { $0.buildCount } }

    /// Whether `query`'s ordering is installed, so a synchronous read of it is a cache hit.
    func isCached(_ query: LibraryQuery) -> Bool {
        state.withLock { $0.current?.query == query }
    }

    /// The cached ordering for `query`, or one built outside the lock. `shouldInstall` is asked
    /// after the build, so a background reader (the idle planner) or a cancelled preparation can
    /// decline and leave the ordering the foreground is paging in place. `isCached` reports
    /// whether the ordering is in the cache when the call returns.
    func ordering(
        for query: LibraryQuery,
        shouldInstall: @Sendable () -> Bool = { true },
        build: @Sendable () -> [LibraryIndexEntry]
    ) -> (ordering: QueryOrdering, isCached: Bool) {
        if let hit = state.withLock({ $0.current?.query == query ? $0.current : nil }) {
            return (hit, true)
        }
        let built = QueryOrdering(query: query, entries: build())
        guard shouldInstall() else { return (built, false) }
        state.withLock {
            $0.current = built
            $0.buildCount += 1
        }
        return (built, true)
    }
}

/// Paged, index-side library browsing with UUID-keyed selection.
///
/// `LibraryQueryController` owns no AppKit objects and never materialises `PhotoAsset`.  A caller
/// may retain it on a view model, request pages as needed, and separately resolve a selected UUID
/// through the package when an editor actually needs the full record.
struct LibraryQueryController: Sendable {
    typealias Index = LibraryIndexProjection
    typealias Item = LibraryQueryItem

    let index: LibraryIndexProjection
    let pageSize: Int
    private(set) var selectedAssetIDs: Set<PortablePhotoAssetID>
    private(set) var activeAssetID: PortablePhotoAssetID?
    /// The index is immutable for the life of a controller, so its identity is the index
    /// generation: a changed index is a new controller with a new, empty cache. Copies share it.
    private let orderCache = OrderedEntriesCache()

    init(
        index: LibraryIndexProjection,
        pageSize: Int = 500,
        selectedAssetIDs: Set<PortablePhotoAssetID> = [],
        activeAssetID: PortablePhotoAssetID? = nil
    ) {
        self.index = index
        self.pageSize = max(1, pageSize)
        let validSelectedIDs = selectedAssetIDs.filter(index.contains)
        self.selectedAssetIDs = validSelectedIDs
        self.activeAssetID =
            activeAssetID.flatMap { validSelectedIDs.contains($0) ? $0 : nil }
            ?? validSelectedIDs.first
    }

    init(package: PortableLibraryPackage, pageSize: Int = 500) throws {
        try self.init(index: LibraryIndexProjection(package: package), pageSize: pageSize)
    }

    init(indexURL: URL, pageSize: Int = 500) throws {
        try self.init(index: LibraryIndexProjection.load(from: indexURL), pageSize: pageSize)
    }

    var totalCount: Int { index.count }
    var selectedIDs: Set<PortablePhotoAssetID> { selectedAssetIDs }
    var activeID: PortablePhotoAssetID? { activeAssetID }

    func page(
        at pageIndex: Int,
        query: LibraryQuery = .all
    ) -> LibraryQueryPage {
        let safePageIndex = max(0, pageIndex)
        let ordered = orderedEntries(query: query)
        let start = min(ordered.count, safePageIndex * pageSize)
        let end = min(ordered.count, start + pageSize)
        let items = ordered[start..<end].map { entry in
            LibraryQueryItem(
                assetID: entry.assetID,
                recordPath: entry.recordPath,
                summary: entry.summary,
                isSelected: selectedAssetIDs.contains(entry.assetID)
            )
        }
        return LibraryQueryPage(
            pageIndex: safePageIndex,
            pageSize: pageSize,
            totalCount: ordered.count,
            items: Array(items)
        )
    }

    /// Every matching asset ID in query order, from one filter and one sort. Index-side planners
    /// (idle warming) use this instead of walking `page(at:)`, which repeats the full ordering
    /// for each requested page.
    ///
    /// A planner is a background reader: when the query is not already cached it sorts without
    /// installing, so it can never evict the ordering the foreground is paging.
    func orderedAssetIDs(query: LibraryQuery = .all) -> [PortablePhotoAssetID] {
        orderCache.ordering(
            for: query, shouldInstall: { false }, build: { buildOrderedEntries(query: query) }
        ).ordering.entries.map(\.assetID)
    }

    /// Filters and sorts for `query` off the caller's executor and installs the result in this
    /// generation's cache, so the synchronous `page`, `pageIndex`, and selection calls that follow
    /// are cache hits. A cancelled preparation discards its result rather than evicting the
    /// ordering of the request that superseded it. Returns whether the ordering is now cached.
    @concurrent
    func prepareOrdering(query: LibraryQuery) async -> Bool {
        orderCache.ordering(
            for: query, shouldInstall: { !Task.isCancelled },
            build: { buildOrderedEntries(query: query) }
        ).isCached
    }

    /// Entries below which filtering and sorting inline costs less than preparing off-main (a few
    /// milliseconds), so small libraries publish synchronously with no task hop.
    static let inlineOrderingEntryLimit = 256

    /// Whether the synchronous `page`, `pageIndex`, and selection calls for `query` will return
    /// without a noticeable filter or sort: the ordering is installed for this index generation, or
    /// the index is small enough to order inline.
    func hasCachedOrdering(for query: LibraryQuery) -> Bool {
        index.count <= Self.inlineOrderingEntryLimit || orderCache.isCached(query)
    }

    /// How many times this index generation has installed a filtered and sorted ordering.
    var orderedEntriesBuildCount: Int { orderCache.buildCount }

    /// The page that holds an asset for a query, or nil when the query excludes it. The position
    /// comes from the ordering already cached for the query, so no page is built or scanned.
    func pageIndex(of assetID: PortablePhotoAssetID, query: LibraryQuery = .all) -> Int? {
        ordering(for: query).positions[assetID].map { $0 / pageSize }
    }

    private func orderedEntries(query: LibraryQuery) -> [LibraryIndexEntry] {
        ordering(for: query).entries
    }

    private func ordering(for query: LibraryQuery) -> QueryOrdering {
        orderCache.ordering(for: query, build: { buildOrderedEntries(query: query) }).ordering
    }

    private func buildOrderedEntries(query: LibraryQuery) -> [LibraryIndexEntry] {
        let foldedSearchText = query.searchText?.foldedForLibrarySearch
        return index.entries
            .filter { matches($0, query: query, foldedSearchText: foldedSearchText) }
            .sorted { precedes($0, $1, by: query.sort) }
    }

    func page(number: Int, query: LibraryQuery = .all) -> LibraryQueryPage {
        page(at: number, query: query)
    }

    func contains(_ assetID: PortablePhotoAssetID) -> Bool {
        index.contains(assetID)
    }

    mutating func select(_ assetID: PortablePhotoAssetID) {
        guard contains(assetID) else { return }
        selectedAssetIDs = [assetID]
        activeAssetID = assetID
    }

    mutating func toggleSelection(_ assetID: PortablePhotoAssetID) {
        guard contains(assetID) else { return }
        if selectedAssetIDs.contains(assetID) {
            selectedAssetIDs.remove(assetID)
            activeAssetID = selectedAssetIDs.first
        } else {
            selectedAssetIDs.insert(assetID)
            activeAssetID = assetID
        }
    }

    mutating func select(_ assetID: PortablePhotoAssetID, additive: Bool) {
        additive ? toggleSelection(assetID) : select(assetID)
    }

    mutating func setSelection(_ assetIDs: [PortablePhotoAssetID], activeID: PortablePhotoAssetID?)
    {
        selectedAssetIDs = Set(assetIDs.filter(index.contains))
        self.activeAssetID =
            activeID.flatMap { selectedAssetIDs.contains($0) ? $0 : nil }
            ?? selectedAssetIDs.first
    }

    mutating func selectAll(query: LibraryQuery = .all) {
        let foldedSearchText = query.searchText?.foldedForLibrarySearch
        let matching = index.entries.filter {
            matches($0, query: query, foldedSearchText: foldedSearchText)
        }
        selectedAssetIDs = Set(matching.map(\.assetID))
        activeAssetID = matching.first?.assetID
    }

    /// Keep only the selected ids that the query matches. A query or filter change narrows the
    /// selection to this intersection and never adds new matches.
    mutating func restrictSelection(to query: LibraryQuery) {
        guard !selectedAssetIDs.isEmpty else { return }
        // The ordering holds exactly the matching entries, and a caller that prepared it first
        // makes this a lookup per selected id instead of a scan of the whole index.
        let positions = ordering(for: query).positions
        selectedAssetIDs = selectedAssetIDs.filter { positions[$0] != nil }
        if let activeAssetID, selectedAssetIDs.contains(activeAssetID) { return }
        activeAssetID = selectedAssetIDs.first
    }

    mutating func clearSelection() {
        selectedAssetIDs.removeAll()
        activeAssetID = nil
    }

    mutating func reconcileSelection() {
        selectedAssetIDs = selectedAssetIDs.filter(index.contains)
        if let activeAssetID, selectedAssetIDs.contains(activeAssetID)
        {
            self.activeAssetID = activeAssetID
        } else {
            self.activeAssetID = selectedAssetIDs.first
        }
    }

    /// Value counts for each facet over the entries matching every other active filter.
    func facetCounts(query: LibraryQuery) -> LibraryFacetCounts {
        let foldedSearchText = query.searchText?.foldedForLibrarySearch
        var result = LibraryFacetCounts()
        for facet in LibraryFacet.allCases {
            var tally: [String: Int] = [:]
            for entry in index.entries
            where matches(entry, query: query, foldedSearchText: foldedSearchText, ignoring: facet) {
                tally[facet.value(in: entry.summary), default: 0] += 1
            }
            // Selected values stay listed at zero so they can always be deselected.
            for value in query.facets.selected(in: facet) where tally[value] == nil {
                tally[value] = 0
            }
            result.values[facet] = tally
                .map { LibraryFacetValueCount(value: $0.key, count: $0.value) }
                .sorted {
                    if $0.count != $1.count { return $0.count > $1.count }
                    return $0.value.localizedStandardCompare($1.value) == .orderedAscending
                }
        }
        for facet in LibraryRangeFacet.allCases {
            var low = Double.infinity, high = -Double.infinity
            for entry in index.entries where entry.deletedRevision == nil
                && matches(entry, query: query, foldedSearchText: foldedSearchText,
                           ignoringRange: facet) {
                guard let value = facet.value(in: entry.summary) else { continue }
                low = min(low, value)
                high = max(high, value)
            }
            if low <= high { result.ranges[facet] = low...high }
        }
        result.unreadCaptureSettingsCount = index.entries.lazy.filter {
            $0.deletedRevision == nil
                && ($0.summary.captureSettings == nil || $0.summary.captureDateISO == nil)
        }.count
        return result
    }

    private func matches(
        _ entry: LibraryIndexEntry,
        query: LibraryQuery,
        foldedSearchText: String?,
        ignoring ignoredFacet: LibraryFacet? = nil,
        ignoringRange ignoredRange: LibraryRangeFacet? = nil
    ) -> Bool {
        let summary = entry.summary
        guard query.facets.matches(summary, ignoring: ignoredFacet, ignoringRange: ignoredRange)
        else { return false }
        let flag = PhotoFlag(rawValue: summary.flag ?? "none") ?? .none
        guard query.filter.matches(flag: flag, rating: summary.rating ?? 0) else { return false }
        guard let foldedSearchText, !foldedSearchText.isEmpty else { return true }
        let haystack = [
            summary.displayName, summary.label, summary.cameraMake, summary.cameraModel,
            summary.lens, summary.captureDate,
        ].compactMap { $0 }.joined(separator: " ").foldedForLibrarySearch
        return haystack.contains(foldedSearchText)
    }

    private func precedes(
        _ lhs: LibraryIndexEntry,
        _ rhs: LibraryIndexEntry,
        by sort: LibraryQuerySort
    ) -> Bool {
        let comparison = compare(lhs, rhs, key: sort.key)
        if comparison == .orderedSame { return lhs.assetID.raw < rhs.assetID.raw }
        return sort.direction == .ascending
            ? comparison == .orderedAscending
            : comparison == .orderedDescending
    }

    private func compare(
        _ lhs: LibraryIndexEntry,
        _ rhs: LibraryIndexEntry,
        key: LibraryQuerySortKey
    ) -> ComparisonResult {
        let left = lhs.summary
        let right = rhs.summary
        switch key {
        case .rating:
            return compare(left.rating ?? 0, right.rating ?? 0)
        case .assetRevision:
            return compare(left.assetRevision, right.assetRevision)
        case .displayName:
            return compare(left.displayName, right.displayName)
        case .captureDate:
            return compareOptional(left.captureDate, right.captureDate)
        case .flag:
            return compare(left.flag ?? "none", right.flag ?? "none")
        case .label:
            return compareOptional(left.label, right.label)
        case .camera:
            return compareOptional(
                [left.cameraMake, left.cameraModel].compactMap { $0 }.joined(separator: " ")
                    .nilIfEmpty,
                [right.cameraMake, right.cameraModel].compactMap { $0 }.joined(separator: " ")
                    .nilIfEmpty
            )
        case .lens:
            return compareOptional(left.lens, right.lens)
        case .assetID:
            return compare(lhs.assetID.raw, rhs.assetID.raw)
        }
    }

    private func compare<T: Comparable>(_ lhs: T, _ rhs: T) -> ComparisonResult {
        if lhs == rhs { return .orderedSame }
        return lhs < rhs ? .orderedAscending : .orderedDescending
    }

    private func compare(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let left = lhs.folding(
            options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        let right = rhs.folding(
            options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        if left != right {
            return left < right ? .orderedAscending : .orderedDescending
        }
        // Folded duplicates are common (identical filenames, case, diacritics).
        // The tie-break must compare the originals directly: calling this
        // overload again recurses until the sort overflows the stack.
        if lhs == rhs { return .orderedSame }
        return lhs < rhs ? .orderedAscending : .orderedDescending
    }

    private func compareOptional(_ lhs: String?, _ rhs: String?) -> ComparisonResult {
        switch (lhs, rhs) {
        case (nil, nil): .orderedSame
        case (nil, _): .orderedDescending
        case (_, nil): .orderedAscending
        case (let left?, let right?): compare(left, right)
        }
    }
}

extension String {
    fileprivate var foldedForLibrarySearch: String {
        folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
}
