import CoreGraphics
import Foundation

/// The two records a photo can have in the packed thumbnail store.
///
/// A photo keeps at most one of each: the unedited `original` and the `latestEdited` frame. Stable
/// keys — derived from the asset UUID and the kind, never from an edit or Look — mean a replacement
/// appends new bytes and moves the index pointer instead of accumulating one live key per edit.
enum ThumbnailFrameKind: Sendable, Equatable, CaseIterable {
    case original
    case edited

    var presentationKind: PresentationFrameKind {
        switch self {
        case .original: return .originalThumbnail480
        case .edited: return .editedThumbnail480
        }
    }

    /// Embeds the raster size so a size change retires older records as plain cache misses
    /// instead of serving soft pixels. The `*Thumbnail480` kind names predate the size bump and
    /// stay as persisted identifiers.
    fileprivate var keySuffix: String {
        let size = PlatformThumbnailProvider.libraryMaxPixelSize
        switch self {
        case .original: return "o\(size)"
        case .edited: return "e\(size)"
        }
    }
}

/// Bounds for visible-window frame reads. Named so a test can assert them and a change has one
/// place to land.
enum ThumbnailFrameReadPolicy {
    /// How many pack reads may be admitted at once. Enforced by `ImageWorkScheduler`'s frame-read
    /// lane, which also holds new reads while editor work is contended.
    static let maxConcurrentReads = 4
    /// Photos read beyond the visible set: one page of the photos that follow the window.
    static let prefetchPageSize = 24

    /// The most photos one window may read: everything visible plus one prefetch page.
    static func windowCap(visibleCount: Int) -> Int {
        max(0, visibleCount) + prefetchPageSize
    }

    /// The photos to read for a window: every visible ID, then at most one prefetch page of
    /// `following`, without duplicates and never above `windowCap`.
    static func window(
        visible: [PhotoAssetID], following: [PhotoAssetID]
    ) -> [PhotoAssetID] {
        var seen = Set<PhotoAssetID>()
        var result: [PhotoAssetID] = []
        result.reserveCapacity(windowCap(visibleCount: visible.count))
        for id in visible where seen.insert(id).inserted { result.append(id) }
        var prefetched = 0
        for id in following where prefetched < prefetchPageSize {
            guard seen.insert(id).inserted else { continue }
            result.append(id)
            prefetched += 1
        }
        return result
    }
}

/// Injectable timer sleep for deterministic thumbnail batching tests.
struct ThumbnailFrameStoreFlushTimer: Sendable {
    let sleep: @Sendable (Duration) async throws -> Void

    init(
        sleep: @escaping @Sendable (Duration) async throws -> Void = { duration in
            try await Task.sleep(for: duration)
        }
    ) {
        self.sleep = sleep
    }
}

/// How an unedited thumbnail is expressed in the shared frame model, so the same classifier answers
/// "may these pixels stand in for this photo?" for every frame kind.
enum OriginalThumbnailSignature {
    /// Stands in for the edit hash: an original has no edit.
    static let editHash = "original"

    static func signature(for identity: PortablePhotoIdentity) -> FrameSignature {
        FrameSignature(
            source: identity, editHash: editHash, look: .none,
            workingSpace: .current, pixelEpoch: RenderPipeline.pixelEpoch
        )
    }

    static func currentInputs(for identity: PortablePhotoIdentity) -> FrameCurrentInputs {
        FrameCurrentInputs(source: identity, editHash: editHash, look: LookSignature.none)
    }
}

/// Runtime facade over the package's packed thumbnail store (`Derived/Thumbnails`).
///
/// The store is rebuildable presentation cache, never package truth. Construction performs no I/O;
/// the packed store opens on first use, off the main actor. Every failure is scoped: a missing,
/// truncated, or corrupt pack, a stale offset, or an unreadable index is a miss — the affected
/// records regenerate from source — and nothing here can make a package fail to open or validate.
///
/// Writes are coalesced. The packed store rewrites its whole index per append, so records wait in
/// memory (and are readable there) and reach disk as one batch after a short quiet period, when the
/// batch reaches `maxPendingWrites`, after `maxPendingWriteAge`, or when `flush()` is called.
///
/// A failed batch stays queued for a retry that backs off exponentially, so a rejecting cache costs
/// one attempt per backoff interval rather than one per record. While writes keep failing, queued
/// records are bounded by `maxRetainedPendingWrites` and `maxRetainedPendingRasterBytes`; the oldest
/// are discarded and regenerate from package originals when next requested.
actor ThumbnailFrameStore {
    static let flushDelay: Duration = .milliseconds(250)
    /// Maximum time a settled thumbnail batch stays only in memory while writes keep arriving.
    static let maxPendingWriteAge: Duration = .seconds(2)
    static let maxPendingWrites = 32
    /// Queued records kept while flushes fail. Beyond this the oldest are discarded, so the bound
    /// holds for as long as the cache rejects writes.
    static let maxRetainedPendingWrites = 128
    /// Encoded raster bytes kept while flushes fail. Envelope headers are not counted; they are a
    /// small fixed size per record.
    static let maxRetainedPendingRasterBytes = 8 * 1024 * 1024
    /// Delay before retrying a failed batch. Each consecutive failure doubles it up to the maximum.
    static let failureBackoffInitial: Duration = .seconds(2)
    static let failureBackoffMaximum: Duration = .seconds(60)

    struct Hit: Sendable {
        let frame: PresentationFrame
        let image: CGImage
    }

    struct StoredFrames: Sendable {
        let original: Hit?
        let edited: Hit?
        let originalCorrupt: Bool
        let editedCorrupt: Bool

        init(
            original: Hit?, edited: Hit?, originalCorrupt: Bool = false,
            editedCorrupt: Bool = false
        ) {
            self.original = original
            self.edited = edited
            self.originalCorrupt = originalCorrupt
            self.editedCorrupt = editedCorrupt
        }
    }

    /// A record waiting for its batch. `sequence` orders admission, so the smallest value is the
    /// oldest record and the first to be discarded when a limit is reached.
    private struct PendingRecord {
        let frame: PresentationFrame
        let sequence: UInt64
        let rasterByteCount: Int
    }

    private let directory: URL
    private let workScheduler: ImageWorkScheduler?
    private let flushTimer: ThumbnailFrameStoreFlushTimer
    /// Retention caps for the on-disk packed cache. The platform default is unbounded on macOS
    /// (the pre-P2-05 behavior) and tier-bounded on iOS; see `ThumbnailStorageBudget`.
    private var storageBudget: ThumbnailStorageBudget
    /// Last-use order of live packed keys within this session, for budget eviction. A write or a
    /// successful read counts as use; keys never touched this session sort oldest. While no packed
    /// cap is active, only the most recently used keys are kept (see `recordAccess`), and a
    /// forgotten key sorts with the never-touched ones.
    private var accessSequenceByKey: [String: UInt64] = [:]
    private var nextAccessSequence: UInt64 = 0
    /// Keys the uncapped tracker is pruned back to once it holds twice as many. The default exceeds
    /// every platform entry cap, so a cap installed later still finds the order it needs.
    private let uncappedAccessCapacity: Int
    var trackedAccessKeyCount: Int { accessSequenceByKey.count }
    private let placeholderSweepJobID = ImageWorkScheduler.JobID(
        "placeholder-thumbnail-sweep-\(UUID().uuidString)"
    )
    private var store: PortablePackagePackedThumbnailStore?
    private var openFailed = false
    private var pending: [String: PendingRecord] = [:]
    private var pendingRasterBytes = 0
    private var nextPendingSequence: UInt64 = 0
    private var quietFlushTask: Task<Void, Never>?
    private var maxAgeFlushTask: Task<Void, Never>?
    private var retryFlushTask: Task<Void, Never>?
    private var pendingBatchID: UInt64?
    private var nextPendingBatchID: UInt64 = 0
    private var quietFlushTimerID: UInt64?
    private var maxAgeFlushTimerID: UInt64?
    private var retryFlushTimerID: UInt64?
    private var consecutiveFlushFailures = 0
    private var nextFlushTimerID: UInt64 = 0
    private var placeholderSweepScheduled = false
    private var placeholderSweepHasMore = false
    private var placeholderSweepCompletedPass = false
    private var placeholderSweepKeys: [String] = []
    private var placeholderSweepCursor = 0
    private(set) var placeholderSweepRecordsExamined = 0
    private(set) var placeholderSweepLargestBatch = 0
    var placeholderSweepIsScheduled: Bool { placeholderSweepScheduled }
    private(set) var placeholderWritesSkipped = 0
    private(set) var readCount = 0
    private(set) var writeCount = 0
    private(set) var indexRewriteCount = 0
    private(set) var quietTriggeredFlushCount = 0
    private(set) var maxAgeTriggeredFlushCount = 0
    private(set) var countTriggeredFlushCount = 0
    private(set) var failedFlushCount = 0
    private(set) var evictedPendingCount = 0
    private(set) var budgetEvictedCount = 0

    init(
        directory: URL, workScheduler: ImageWorkScheduler? = nil,
        storageBudget: ThumbnailStorageBudget = .platform,
        flushTimer: ThumbnailFrameStoreFlushTimer = .init(),
        uncappedAccessCapacity: Int = 8_192
    ) {
        self.directory = directory
        self.workScheduler = workScheduler
        self.storageBudget = storageBudget
        self.flushTimer = flushTimer
        self.uncappedAccessCapacity = max(1, uncappedAccessCapacity)
    }

    nonisolated static func packageDirectory(for packageURL: URL) -> URL {
        KromoraStorage.packageDerivedDirectory(named: "Thumbnails", under: packageURL)
    }

    nonisolated static func key(_ kind: ThumbnailFrameKind, for assetID: PortablePhotoAssetID) -> String? {
        LatestPreviewFrameStore.assetHash(assetID).map { "\($0)-\(kind.keySuffix)" }
    }

    // MARK: Reads

    /// The stored frame for `identity`'s asset, whatever source revision or edit it depicts. The
    /// caller classifies it; this store guarantees only that the bytes are a well-formed frame of
    /// the requested kind for the same asset.
    func read(_ kind: ThumbnailFrameKind, for identity: PortablePhotoIdentity) -> Hit? {
        readWithOutcome(kind, for: identity).hit
    }

    func readWithOutcome(
        _ kind: ThumbnailFrameKind, for identity: PortablePhotoIdentity
    ) -> (hit: Hit?, corrupt: Bool) {
        guard let key = Self.key(kind, for: identity.assetID) else { return (nil, false) }
        readCount += 1
        if let frame = pending[key]?.frame {
            if Self.hasPlaceholderIdentity(frame) {
                removePending(forKey: key)
                return (nil, false)
            }
            guard let image = try? PresentationFrameEnvelope.decodeRaster(of: frame) else {
                return (nil, true)
            }
            recordAccess(forKey: key)
            return (Hit(frame: frame, image: image), false)
        }
        guard openStoreIfNeeded() else { return (nil, false) }
        refreshIfExternallyReplaced()
        var foundDamagedRecord = false
        for attempt in 0..<2 {
            guard let store else { return (nil, false) }
            let lookup: PortablePackagePackedThumbnailStore.LookupResult
            do { lookup = try store.lookup(key) } catch { return (nil, foundDamagedRecord) }
            switch lookup {
            case .missing:
                return (nil, foundDamagedRecord)
            case .stale:
                // The offsets no longer describe these packs. Re-reading the index is the repair
                // when another process compacted them; a second miss stays a miss.
                guard attempt == 0, reloadIndex() else { return (nil, foundDamagedRecord) }
            case .found(let data):
                do {
                    let frame = try PresentationFrameEnvelope.decode(
                        data, expectedAssetID: identity.assetID
                    )
                    if Self.hasPlaceholderIdentity(frame) {
                        removeIfSameRecord(key: key, data: data)
                        return (nil, false)
                    }
                    guard frame.kind == kind.presentationKind else { throw PresentationFrameEnvelope.DecodeError.identityMismatch }
                    let image = try PresentationFrameEnvelope.decodeRaster(of: frame)
                    recordAccess(forKey: key)
                    return (Hit(frame: frame, image: image), false)
                } catch {
                    foundDamagedRecord = true
                    // Bytes that do not decode are either a damaged record or an offset into a
                    // replaced pack. Try a fresh index once; otherwise drop just this pointer.
                    if attempt == 0, reloadIndex() { continue }
                    try? store.remove(keys: [key])
                    return (nil, true)
                }
            }
        }
        return (nil, foundDamagedRecord)
    }

    /// Read a frame's identity and render signature without decoding its raster. The idle warmer
    /// uses this before it asks the source or renderer for pixels, so exact cache hits stay cheap.
    func metadata(
        _ kind: ThumbnailFrameKind, for identity: PortablePhotoIdentity
    ) -> PresentationFrameMetadata? {
        guard let key = Self.key(kind, for: identity.assetID) else { return nil }
        readCount += 1
        if let frame = pending[key]?.frame {
            guard frame.kind == kind.presentationKind,
                  !Self.hasPlaceholderIdentity(frame) else { return nil }
            recordAccess(forKey: key)
            return frame.metadata
        }
        guard openStoreIfNeeded() else { return nil }
        refreshIfExternallyReplaced()
        for attempt in 0..<2 {
            guard let store else { return nil }
            let lookup: PortablePackagePackedThumbnailStore.LookupResult
            do { lookup = try store.lookup(key) } catch { return nil }
            switch lookup {
            case .missing:
                return nil
            case .stale:
                guard attempt == 0, reloadIndex() else { return nil }
            case .found(let data):
                guard let frame = try? PresentationFrameEnvelope.decode(
                    data, expectedAssetID: identity.assetID, includeRaster: false
                ), frame.kind == kind.presentationKind else {
                    if attempt == 0, reloadIndex() { continue }
                    try? store.remove(keys: [key])
                    return nil
                }
                guard !Self.hasPlaceholderIdentity(frame) else {
                    removeIfSameRecord(key: key, data: data)
                    return nil
                }
                recordAccess(forKey: key)
                return frame.metadata
            }
        }
        return nil
    }

    /// Both records of a photo, for a visible-window hydration pass.
    func readFrames(for identity: PortablePhotoIdentity) -> StoredFrames {
        let original = readWithOutcome(.original, for: identity)
        let edited = readWithOutcome(.edited, for: identity)
        return StoredFrames(
            original: original.hit, edited: edited.hit,
            originalCorrupt: original.corrupt, editedCorrupt: edited.corrupt
        )
    }

    // MARK: Writes

    /// Queue a record. A later write for the same key supersedes one not yet on disk.
    func enqueueWrite(_ frame: PresentationFrame) {
        guard !Self.hasPlaceholderIdentity(frame) else {
            placeholderWritesSkipped += 1
            KromoraObservability.event(.frameWriteSkippedPlaceholder)
            return
        }
        guard let kind = ThumbnailFrameKind.allCases.first(where: { $0.presentationKind == frame.kind }),
              let key = Self.key(kind, for: frame.identity.assetID) else { return }
        if pendingBatchID == nil { beginPendingBatch() }
        guard let batchID = pendingBatchID else { return }
        recordAccess(forKey: key)
        admitPending(frame, key: key)
        guard !pending.isEmpty else {
            // Only a single record larger than the byte limit leaves nothing queued.
            clearBatchIfEmpty()
            return
        }
        // During a failure backoff the retry timer owns the next attempt. A new record must not
        // flush early or restart the quiet and age timers, which would retry the cache per write.
        guard !isBackingOff else { return }
        if pending.count >= Self.maxPendingWrites {
            flushPending(trigger: .count)
        } else {
            scheduleQuietFlush(for: batchID)
            scheduleMaxAgeFlush(for: batchID)
        }
    }

    /// Write every queued record now.
    func flush() {
        flushPending(trigger: .explicit)
    }

    /// Drop a photo's record of one kind — for example the edited record after a reset to the
    /// original. The pointer is removed from the index; compaction reclaims the bytes.
    func remove(_ kind: ThumbnailFrameKind, for assetID: PortablePhotoAssetID) {
        guard let key = Self.key(kind, for: assetID) else { return }
        accessSequenceByKey.removeValue(forKey: key)
        removePending(forKey: key)
        clearBatchIfEmpty()
        guard openStoreIfNeeded() else { return }
        refreshIfExternallyReplaced()
        try? store?.remove(keys: [key])
    }

    /// Drop both records of each photo (deletion, source replacement).
    func remove(assetIDs: Set<PortablePhotoAssetID>) {
        let keys = assetIDs.flatMap { id in
            ThumbnailFrameKind.allCases.compactMap { Self.key($0, for: id) }
        }
        for key in keys {
            accessSequenceByKey.removeValue(forKey: key)
            removePending(forKey: key)
        }
        clearBatchIfEmpty()
        guard openStoreIfNeeded() else { return }
        refreshIfExternallyReplaced()
        try? store?.remove(keys: keys)
    }

    // MARK: Maintenance and diagnostics

    /// Compact through this instance so its in-memory index stays consistent with the packs it
    /// rewrote. Queued records are written first so none are lost to the rewrite.
    func compact(
        package: PortableLibraryPackage, lease: PortablePackageLease
    ) throws -> PortablePackagePackedThumbnailStore.CompactionResult {
        flush()
        guard openStoreIfNeeded(), let store else {
            throw PortablePackageError.invalidRelativePath("thumbnail store unavailable")
        }
        refreshIfExternallyReplaced()
        return try store.compact(package: package, lease: lease)
    }

    var liveEntryCount: Int {
        _ = openStoreIfNeeded()
        return store?.liveEntryCount ?? 0
    }

    /// Bytes the live packed index addresses. Pack files can hold more (superseded or
    /// budget-evicted records) until maintenance compaction rewrites them.
    var livePackedByteCount: UInt64 {
        _ = openStoreIfNeeded()
        return store?.spaceAccounting.liveBytes ?? 0
    }

    /// What one clean-cache trim removed and what remains live afterwards.
    struct CleanCacheTrimReport: Sendable, Equatable {
        let evictedEntries: Int
        let liveEntriesAfter: Int
        let liveBytesAfter: UInt64
    }

    /// Adopt a new retention budget, for example when the device tier or a pressure response
    /// tightens it mid-session. Takes effect at the next trim; call `trimCleanCache()` to apply
    /// it immediately.
    func updateStorageBudget(_ budget: ThumbnailStorageBudget) {
        storageBudget = budget
    }

    /// Evict least-recently-used live packed records until `storageBudget` holds. Records are
    /// clean projections: an evicted frame is a plain cache miss and regenerates from its
    /// package original when next requested, so trimming never touches package truth. Records
    /// still pending a write are exempt (they are bounded separately) and are trimmed by the
    /// post-append pass once they land. The freed pack bytes are physical reclaimable space;
    /// maintenance compaction rewrites the packs when its threshold admits them.
    @discardableResult
    func trimCleanCache() -> CleanCacheTrimReport {
        trimPackedStoreToBudget()
    }

    var physicalByteCount: UInt64 {
        _ = openStoreIfNeeded()
        return store?.physicalByteCount ?? 0
    }

    var pendingWriteCount: Int { pending.count }

    /// Encoded raster bytes held by queued records, the quantity `maxRetainedPendingRasterBytes` bounds.
    var pendingRasterByteCount: Int { pendingRasterBytes }

    /// Removes one bounded batch. Production cleanup is admitted through the shared scheduler;
    /// tests can call this to drive a specific number of idle ticks.
    func sweepPlaceholderFrames(maxRecords: Int = 8) {
        guard maxRecords > 0, openStoreIfNeeded() else { return }
        placeholderSweepHasMore = sweepPlaceholderBatch(maxRecords: maxRecords)
        if placeholderSweepHasMore { Task { await schedulePlaceholderSweep() } }
    }

    /// Write anything still queued and stop the flush timer. Call before the owner is released.
    func shutdown() {
        flush()
        cancelFlushTimers()
    }

    // MARK: Internals

    private enum FlushTrigger: Equatable {
        case quiet
        case maxAge
        case count
        case explicit
        case retry
    }

    var isBackingOff: Bool { retryFlushTimerID != nil }

    private func beginPendingBatch() {
        nextPendingBatchID &+= 1
        pendingBatchID = nextPendingBatchID
    }

    /// Queue a record and enforce both retention limits. Replacing a key moves it to the newest
    /// position; the oldest records are discarded and regenerate on demand.
    private func admitPending(_ frame: PresentationFrame, key: String) {
        nextPendingSequence &+= 1
        let rasterByteCount = frame.rasterData.count
        let record = PendingRecord(
            frame: frame, sequence: nextPendingSequence, rasterByteCount: rasterByteCount
        )
        if let replaced = pending.updateValue(record, forKey: key) {
            pendingRasterBytes -= replaced.rasterByteCount
        }
        pendingRasterBytes += rasterByteCount
        while !pending.isEmpty,
              pending.count > Self.maxRetainedPendingWrites
                || pendingRasterBytes > Self.maxRetainedPendingRasterBytes {
            discardOldestPending()
        }
    }

    private func discardOldestPending() {
        guard let oldest = pending.min(by: { $0.value.sequence < $1.value.sequence }) else { return }
        removePending(forKey: oldest.key)
        evictedPendingCount += 1
    }

    private func removePending(forKey key: String) {
        guard let removed = pending.removeValue(forKey: key) else { return }
        pendingRasterBytes -= removed.rasterByteCount
    }

    private func recordAccess(forKey key: String) {
        nextAccessSequence &+= 1
        accessSequenceByKey[key] = nextAccessSequence
        pruneUncappedAccessOrder()
    }

    /// Without a packed cap nothing prunes the map through eviction, so bound it here. Pruning at
    /// twice the capacity keeps the sort's cost amortized across many accesses.
    private func pruneUncappedAccessOrder() {
        guard !storageBudget.hasPackedCap,
              accessSequenceByKey.count > uncappedAccessCapacity * 2 else { return }
        let newestForgotten = accessSequenceByKey.values.sorted(by: >)[uncappedAccessCapacity]
        accessSequenceByKey = accessSequenceByKey.filter { $0.value > newestForgotten }
    }

    /// Oldest-use-first eviction until the live index fits `storageBudget`. Deterministic:
    /// never-touched keys come first (sequence zero, key order breaking ties), then the least
    /// recently written or read. Pending writes are exempt so a trim cannot drop a record that
    /// has not landed yet.
    private func trimPackedStoreToBudget() -> CleanCacheTrimReport {
        guard storageBudget.hasPackedCap else {
            return CleanCacheTrimReport(
                evictedEntries: 0, liveEntriesAfter: store?.liveEntryCount ?? 0,
                liveBytesAfter: store?.spaceAccounting.liveBytes ?? 0
            )
        }
        guard openStoreIfNeeded(), let store else {
            return CleanCacheTrimReport(evictedEntries: 0, liveEntriesAfter: 0, liveBytesAfter: 0)
        }
        refreshIfExternallyReplaced()
        let byteCounts = store.liveEntryByteCounts
        var liveEntries = byteCounts.count
        var liveBytes = byteCounts.values.reduce(UInt64(0), &+)
        guard storageBudget.exceedsPackedCap(liveEntries: liveEntries, liveBytes: liveBytes)
        else {
            return CleanCacheTrimReport(
                evictedEntries: 0, liveEntriesAfter: liveEntries, liveBytesAfter: liveBytes
            )
        }
        let candidates = byteCounts.keys
            .filter { pending[$0] == nil }
            .sorted { lhs, rhs in
                let left = accessSequenceByKey[lhs] ?? 0
                let right = accessSequenceByKey[rhs] ?? 0
                return left != right ? left < right : lhs < rhs
            }
        var victims: [String] = []
        for key in candidates {
            guard storageBudget.exceedsPackedCap(liveEntries: liveEntries, liveBytes: liveBytes)
            else { break }
            victims.append(key)
            liveEntries -= 1
            liveBytes -= byteCounts[key] ?? 0
        }
        guard !victims.isEmpty else {
            return CleanCacheTrimReport(
                evictedEntries: 0, liveEntriesAfter: liveEntries, liveBytesAfter: liveBytes
            )
        }
        do {
            try store.remove(keys: victims)
        } catch {
            return CleanCacheTrimReport(
                evictedEntries: 0, liveEntriesAfter: store.liveEntryCount,
                liveBytesAfter: store.spaceAccounting.liveBytes
            )
        }
        budgetEvictedCount += victims.count
        for key in victims { accessSequenceByKey.removeValue(forKey: key) }
        // Forget keys another instance removed from the index since they were last touched here.
        accessSequenceByKey = accessSequenceByKey.filter {
            byteCounts[$0.key] != nil || pending[$0.key] != nil
        }
        return CleanCacheTrimReport(
            evictedEntries: victims.count,
            liveEntriesAfter: store.liveEntryCount,
            liveBytesAfter: store.spaceAccounting.liveBytes
        )
    }

    private func nextTimerID() -> UInt64 {
        nextFlushTimerID &+= 1
        return nextFlushTimerID
    }

    private func scheduleQuietFlush(for batchID: UInt64) {
        quietFlushTask?.cancel()
        let timerID = nextTimerID()
        quietFlushTimerID = timerID
        let deadline = ContinuousClock.now.advanced(by: Self.flushDelay)
        let sleep = flushTimer.sleep
        quietFlushTask = Task { [weak self] in
            let remaining = max(.zero, ContinuousClock.now.duration(to: deadline))
            do { try await sleep(remaining) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.flushScheduled(batchID: batchID, timerID: timerID, trigger: .quiet)
        }
    }

    private func scheduleMaxAgeFlush(for batchID: UInt64) {
        guard maxAgeFlushTask == nil else { return }
        let timerID = nextTimerID()
        maxAgeFlushTimerID = timerID
        let deadline = ContinuousClock.now.advanced(by: Self.maxPendingWriteAge)
        let sleep = flushTimer.sleep
        maxAgeFlushTask = Task { [weak self] in
            let remaining = max(.zero, ContinuousClock.now.duration(to: deadline))
            do { try await sleep(remaining) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.flushScheduled(batchID: batchID, timerID: timerID, trigger: .maxAge)
        }
    }

    private func flushScheduled(batchID: UInt64, timerID: UInt64, trigger: FlushTrigger) {
        guard pendingBatchID == batchID, !pending.isEmpty else { return }
        switch trigger {
        case .quiet:
            guard quietFlushTimerID == timerID else { return }
            quietFlushTask = nil
            quietFlushTimerID = nil
        case .maxAge:
            guard maxAgeFlushTimerID == timerID else { return }
            maxAgeFlushTask = nil
            maxAgeFlushTimerID = nil
        case .count, .explicit, .retry:
            return
        }
        flushPending(trigger: trigger)
    }

    /// Schedules the next attempt for a failed batch. The delay comes from the consecutive failure
    /// count, so a cache that stays unavailable is retried less and less often.
    private func scheduleFailureRetry(after delay: Duration) {
        let timerID = nextTimerID()
        retryFlushTimerID = timerID
        let sleep = flushTimer.sleep
        retryFlushTask = Task { [weak self] in
            do { try await sleep(delay) } catch { return }
            guard !Task.isCancelled else { return }
            await self?.retryFlushScheduled(timerID: timerID)
        }
    }

    private func retryFlushScheduled(timerID: UInt64) {
        guard retryFlushTimerID == timerID else { return }
        retryFlushTask = nil
        retryFlushTimerID = nil
        flushPending(trigger: .retry)
    }

    /// Doubles from `failureBackoffInitial` for each consecutive failure, capped at
    /// `failureBackoffMaximum`.
    private static func failureBackoff(afterFailures failures: Int) -> Duration {
        let doublings = min(max(failures - 1, 0), 6)
        return min(failureBackoffInitial * (1 << doublings), failureBackoffMaximum)
    }

    private func cancelFlushTimers() {
        quietFlushTask?.cancel()
        quietFlushTask = nil
        quietFlushTimerID = nil
        maxAgeFlushTask?.cancel()
        maxAgeFlushTask = nil
        maxAgeFlushTimerID = nil
        retryFlushTask?.cancel()
        retryFlushTask = nil
        retryFlushTimerID = nil
    }

    private func clearBatchIfEmpty() {
        guard pending.isEmpty else { return }
        cancelFlushTimers()
        pendingBatchID = nil
    }

    private func flushPending(trigger: FlushTrigger) {
        cancelFlushTimers()
        guard !pending.isEmpty else {
            pendingBatchID = nil
            return
        }
        switch trigger {
        case .quiet: quietTriggeredFlushCount += 1
        case .maxAge: maxAgeTriggeredFlushCount += 1
        case .count: countTriggeredFlushCount += 1
        case .explicit, .retry: break
        }
        let batch = pending
        let batchRasterBytes = pendingRasterBytes
        pending.removeAll(keepingCapacity: true)
        pendingRasterBytes = 0
        pendingBatchID = nil
        var records: [PortablePackagePackedThumbnailStore.Record] = []
        records.reserveCapacity(batch.count)
        for (key, record) in batch {
            guard let data = try? PresentationFrameEnvelope.encode(record.frame) else { continue }
            records.append(.init(key: key, data: data))
        }
        guard !records.isEmpty else { return }
        var didAppend = false
        for attempt in 0..<2 {
            guard openStoreIfNeeded(), let store else { break }
            refreshIfExternallyReplaced()
            do {
                try store.append(records: records)
                writeCount += records.count
                indexRewriteCount += 1
                didAppend = true
                break
            } catch {
                // A deleted `Derived/Thumbnails` or an unwritable pack: reopen from scratch once so
                // the directory is recreated, then give up quietly. The records regenerate.
                self.store = nil
                openFailed = false
                guard attempt == 0 else { break }
            }
        }
        guard !didAppend else {
            consecutiveFlushFailures = 0
            _ = trimPackedStoreToBudget()
            return
        }

        // Appends publish one index after all pack bytes are written, so the last published index
        // still reads correctly. Keep the batch for a retry after a backoff instead of letting the
        // next write trigger another attempt.
        openFailed = false
        failedFlushCount += 1
        consecutiveFlushFailures += 1
        pending = batch
        pendingRasterBytes = batchRasterBytes
        beginPendingBatch()
        let retryDelay = Self.failureBackoff(afterFailures: consecutiveFlushFailures)
        scheduleFailureRetry(after: retryDelay)
        KromoraObservability.thumbnailDiagnostic(
            .thumbnailFrameWriteFailed,
            detail: "failures=\(consecutiveFlushFailures) pending=\(pending.count) "
                + "rasterBytes=\(pendingRasterBytes) discarded=\(evictedPendingCount) "
                + "retryMs=\(retryDelay.components.seconds * 1_000)"
        )
    }

    private func openStoreIfNeeded() -> Bool {
        if store != nil {
            Task { [weak self] in await self?.schedulePlaceholderSweep() }
            return true
        }
        guard !openFailed else { return false }
        do {
            store = try PortablePackagePackedThumbnailStore(at: directory)
            Task { [weak self] in await self?.schedulePlaceholderSweep() }
            return true
        } catch {
            // An unreadable or unsupported index is cache damage, not a package problem. Discard
            // the index; the orphaned pack bytes are reclaimed by compaction.
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("index.json"))
            do {
                store = try PortablePackagePackedThumbnailStore(at: directory)
                Task { [weak self] in await self?.schedulePlaceholderSweep() }
                return true
            } catch {
                openFailed = true
                return false
            }
        }
    }

    private func removeIfSameRecord(key: String, data: Data) {
        guard let store,
              case .found(let current) = try? store.lookup(key), current == data else { return }
        try? store.remove(keys: [key])
    }

    private func sweepPlaceholderBatch(maxRecords: Int) -> Bool {
        guard let store else { return false }
        if placeholderSweepKeys.isEmpty {
            placeholderSweepKeys = store.keys.sorted()
            placeholderSweepCursor = 0
        }
        let start = min(placeholderSweepCursor, placeholderSweepKeys.count)
        let batch = Array(placeholderSweepKeys.dropFirst(start).prefix(maxRecords))
        placeholderSweepRecordsExamined += batch.count
        placeholderSweepLargestBatch = max(placeholderSweepLargestBatch, batch.count)
        for key in batch {
            guard case .found(let data) = try? store.lookup(key),
                  let frame = try? PresentationFrameEnvelope.decode(data, expectedAssetID: nil),
                  Self.hasPlaceholderIdentity(frame) else { continue }
            removeIfSameRecord(key: key, data: data)
        }
        placeholderSweepCursor = min(start + batch.count, placeholderSweepKeys.count)
        let hasMore = placeholderSweepCursor < placeholderSweepKeys.count
        if !hasMore {
            placeholderSweepCompletedPass = true
            placeholderSweepKeys = []
            placeholderSweepCursor = 0
        }
        return hasMore
    }

    private func schedulePlaceholderSweep() async {
        guard !placeholderSweepScheduled, !placeholderSweepCompletedPass, let workScheduler
        else { return }
        placeholderSweepScheduled = true
        let admitted = await workScheduler.enqueuePackageIO(
            id: placeholderSweepJobID, lane: .maintenance, priority: .background,
            onTerminal: { [weak self] outcome in
                Task { await self?.placeholderSweepFinished(outcome: outcome) }
            },
            operation: { [weak self] in
                guard let self else { return }
                await self.runScheduledPlaceholderSweep()
            }
        )
        if !admitted { placeholderSweepScheduled = false }
    }

    private func runScheduledPlaceholderSweep() {
        placeholderSweepHasMore = sweepPlaceholderBatch(maxRecords: 8)
    }

    private func placeholderSweepFinished(outcome: ImageWorkScheduler.TerminalOutcome) async {
        placeholderSweepScheduled = false
        if outcome == .completed, placeholderSweepHasMore { await schedulePlaceholderSweep() }
    }

    private static func hasPlaceholderIdentity(_ frame: PresentationFrame) -> Bool {
        frame.identity.sourceFingerprint.isBrowsingPlaceholder
            || frame.signature.source.sourceFingerprint.isBrowsingPlaceholder
    }

    private func refreshIfExternallyReplaced() {
        guard let store, store.indexChangedOnDisk else { return }
        _ = reloadIndex()
    }

    @discardableResult
    private func reloadIndex() -> Bool {
        guard let store else { return false }
        do {
            try store.reloadIndex()
            return true
        } catch {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent("index.json"))
            self.store = nil
            return openStoreIfNeeded()
        }
    }
}
