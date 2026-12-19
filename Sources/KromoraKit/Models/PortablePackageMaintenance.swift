import Foundation

/// The retention policy for immutable edit sidecars.
///
/// The newest revisions and explicitly protected revisions are always retained. A revision is
/// only removed when its pointer is removed from the asset record in the same transaction as its
/// sidecars, so a reader can never observe a dangling retained pointer.
struct PortablePackageMaintenancePolicy: Sendable, Equatable {
    var maximumEditRevisions: Int
    var protectedRevisions: [String: Set<UInt64>]
    /// Packed-thumbnail pack rewrites run only when at least this many bytes are reclaimable…
    var minimumReclaimableThumbnailBytes: UInt64
    /// …and at least this fraction of the pack bytes on disk is reclaimable. Both bounds must hold,
    /// so a large healthy cache with a little churn is not rewritten for a few kilobytes.
    var minimumReclaimableThumbnailFraction: Double

    init(
        maximumEditRevisions: Int = 20,
        protectedRevisions: [String: Set<UInt64>] = [:],
        minimumReclaimableThumbnailBytes: UInt64 = 16 * 1024 * 1024,
        minimumReclaimableThumbnailFraction: Double = 0.25
    ) {
        self.maximumEditRevisions = max(1, maximumEditRevisions)
        self.protectedRevisions = protectedRevisions
        self.minimumReclaimableThumbnailBytes = minimumReclaimableThumbnailBytes
        self.minimumReclaimableThumbnailFraction = min(1, max(0, minimumReclaimableThumbnailFraction))
    }

    static let `default` = Self()

    func isProtected(_ revision: UInt64, for assetID: PortablePhotoAssetID) -> Bool {
        protectedRevisions[assetID.raw]?.contains(revision) == true
    }

    var thumbnailRewriteThreshold: PortablePackagePackedThumbnailStore.RewriteThreshold {
        .init(
            minimumBytes: minimumReclaimableThumbnailBytes,
            minimumFraction: minimumReclaimableThumbnailFraction
        )
    }
}

struct PortablePackageMaintenanceOptions: Sendable, Equatable {
    var policy: PortablePackageMaintenancePolicy
    var faultInjector: PortablePackageFaultInjector?

    init(
        policy: PortablePackageMaintenancePolicy = .default,
        faultInjector: PortablePackageFaultInjector? = nil
    ) {
        self.policy = policy
        self.faultInjector = faultInjector
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.policy == rhs.policy
    }
}

enum PortablePackageMaintenanceError: Error, Equatable, Sendable, CustomStringConvertible {
    case schedulerRejected

    var description: String {
        switch self {
        case .schedulerRejected:
            return "Portable package maintenance was rejected because the package-I/O scheduler is full"
        }
    }
}

struct PortablePackageRevisionCompactionResult: Equatable, Sendable {
    let assetsScanned: Int
    let revisionsBefore: Int
    let revisionsAfter: Int
    let revisionsRemoved: Int
}

struct PortablePackageThumbnailCompactionResult: Equatable, Sendable {
    let bytesBefore: UInt64
    let bytesAfter: UInt64
    let indexedEntriesBefore: Int
    let indexedEntriesAfter: Int
    let staleEntriesRemoved: Int
    /// False when the store was below the reclaim threshold and no pack was read or written.
    let rewritten: Bool
}

struct PortablePackageMaintenanceResult: Equatable, Sendable {
    let revisions: PortablePackageRevisionCompactionResult
    let thumbnails: PortablePackageThumbnailCompactionResult
}

/// A rebuildable packed-thumbnail store owned by a portable package's Derived directory.
///
/// The index is the only source of live offsets. Appending a replacement leaves the previous
/// bytes in place; compaction copies only values that the current index can still read and then
/// publishes the new packs and index through the package transaction.
final class PortablePackagePackedThumbnailStore {

    struct Record: Sendable {
        let key: String
        let data: Data
    }

    enum LookupResult: Equatable, Sendable {
        case found(Data)
        case missing
        case stale
    }

    struct ScanResult: Equatable, Sendable {
        let indexedEntries: Int
        let validEntries: Int
        let staleEntries: Int
    }

    struct CompactionResult: Equatable, Sendable {
        let bytesBefore: UInt64
        let bytesAfter: UInt64
        let indexedEntriesBefore: Int
        let indexedEntriesAfter: Int
        let staleEntriesRemoved: Int
        /// False when the threshold declined the rewrite; `bytesAfter` then equals `bytesBefore`.
        let rewritten: Bool
    }

    /// Bytes in the pack files compared with the bytes the index still addresses.
    struct SpaceAccounting: Equatable, Sendable {
        let packBytes: UInt64
        let liveBytes: UInt64

        var reclaimableBytes: UInt64 { packBytes > liveBytes ? packBytes - liveBytes : 0 }
    }

    /// When a rewrite is worth its I/O. Reclaimable bytes must reach both bounds, and a store with
    /// nothing reclaimable is never rewritten, whatever the bounds.
    struct RewriteThreshold: Equatable, Sendable {
        let minimumBytes: UInt64
        let minimumFraction: Double

        /// Rewrites whenever anything is reclaimable. Explicit callers such as tests use this.
        static let any = Self(minimumBytes: 0, minimumFraction: 0)

        func admits(_ accounting: SpaceAccounting) -> Bool {
            let reclaimable = accounting.reclaimableBytes
            guard reclaimable > 0, reclaimable >= minimumBytes else { return false }
            return Double(reclaimable) >= minimumFraction * Double(accounting.packBytes)
        }
    }

    private struct Entry: Codable, Equatable, Sendable {
        let key: String
        let shard: Int
        var offset: UInt64
        var length: UInt64
    }

    private struct IndexFile: Codable, Sendable {
        let schemaVersion: Int
        let entries: [Entry]
    }

    /// A compaction whose replacement packs and index are staged but not yet published.
    private struct CompactionPass {
        let entries: [String: Entry]
        let indexedEntriesBefore: Int
        let staleEntriesRemoved: Int
        let bytesBefore: UInt64
        /// The on-disk index this pass was planned from. Publication is valid only while it still matches.
        let basis: IndexStamp?
        var transaction: PortablePackageTransaction
    }

    private static let schemaVersion = 1
    /// Plan-and-publish attempts that run without the generation lock before a pass takes it.
    private static let optimisticCompactionAttempts = 3
    /// A hidden, empty file beside the packs. Its `flock` is the generation lock; hidden so that
    /// `physicalByteCount` and package validation skip it.
    private static let generationLockName = ".generation.lock"

    private let fileManager = FileManager.default
    private let rootURL: URL
    private let indexURL: URL
    private let generationLockURL: URL
    private var entries: [String: Entry]
    /// The on-disk index that `entries` was read from or written as. Every index publication replaces
    /// the file, so any change in the stamp means another writer has published since.
    private var indexStamp: IndexStamp?

    private struct IndexStamp: Equatable, Sendable {
        let inode: UInt64
        let size: Int
        let modifiedSeconds: Int
        let modifiedNanoseconds: Int
    }

    init(at rootURL: URL) throws {
        self.rootURL = rootURL.standardizedFileURL
        self.indexURL = self.rootURL.appendingPathComponent("index.json")
        self.generationLockURL = self.rootURL.appendingPathComponent(Self.generationLockName)
        try fileManager.createDirectory(at: self.rootURL, withIntermediateDirectories: true)
        entries = [:]
        try reloadIndex()
    }

    /// Re-read the on-disk index under the generation lock. A process that compacts the packs
    /// (package maintenance) replaces both packs and index, so a long-lived runtime instance must drop
    /// offsets it cached before.
    func reloadIndex() throws {
        try withGenerationLock(exclusive: false) { try reloadIndexUnlocked() }
    }

    /// True when another writer (an append, a removal, or a compaction, in this process or another)
    /// published an index since this instance last read or wrote it.
    var indexChangedOnDisk: Bool { currentIndexStamp() != indexStamp }

    private func currentIndexStamp() -> IndexStamp? {
        var status = stat()
        guard stat(indexURL.path, &status) == 0 else { return nil }
        return IndexStamp(
            inode: UInt64(status.st_ino), size: Int(status.st_size),
            modifiedSeconds: Int(status.st_mtimespec.tv_sec),
            modifiedNanoseconds: Int(status.st_mtimespec.tv_nsec)
        )
    }

    /// Runs `body` while holding the generation lock. Every read, append, removal and publication
    /// takes it, from any instance in any process, so a reader never pairs an index with packs from
    /// another generation and a publication never lands between another writer's pack bytes and its
    /// index. The lock is not re-entrant: public entry points take it once and call `…Unlocked` helpers.
    private func withGenerationLock<T>(exclusive: Bool = true, _ body: () throws -> T) throws -> T {
        let descriptor = open(generationLockURL.path, O_RDWR | O_CREAT, 0o644)
        guard descriptor >= 0 else {
            throw PortablePackageError.invalidRelativePath("thumbnail generation lock unavailable")
        }
        defer { close(descriptor) }
        let operation = exclusive ? LOCK_EX : LOCK_SH
        while flock(descriptor, operation) != 0 {
            guard errno == EINTR else {
                throw PortablePackageError.invalidRelativePath("thumbnail generation lock unavailable")
            }
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }

    private func reloadIndexUnlocked() throws {
        // Stamp before reading: a writer that publishes mid-read leaves a stamp behind that no longer
        // matches, so the next check reloads instead of trusting entries from the older file.
        let basis = currentIndexStamp()
        guard basis != nil else {
            entries = [:]
            indexStamp = nil
            return
        }
        let index = try PackageJSONCoder.decode(IndexFile.self, from: Data(contentsOf: indexURL))
        guard index.schemaVersion == Self.schemaVersion else {
            throw PortablePackageError.invalidRelativePath("unsupported thumbnail index schema")
        }
        entries = Dictionary(index.entries.map { ($0.key, $0) }, uniquingKeysWith: { _, last in last })
        indexStamp = basis
    }

    private func refreshUnlocked() throws {
        guard indexChangedOnDisk else { return }
        try reloadIndexUnlocked()
    }

    var liveEntryCount: Int { entries.count }

    var keys: [String] { Array(entries.keys) }

    var physicalByteCount: UInt64 {
        regularFileBytes { _ in true }
    }

    /// Pack bytes on disk against the bytes the index addresses. Costs one directory listing and an
    /// in-memory sum, so the maintenance gate can decide before any value is read.
    var spaceAccounting: SpaceAccounting {
        let liveBytes = entries.values.reduce(into: UInt64(0)) { $0 += $1.length }
        return SpaceAccounting(
            packBytes: regularFileBytes { $0.pathExtension == "pack" }, liveBytes: liveBytes
        )
    }

    private func regularFileBytes(where include: (URL) -> Bool) -> UInt64 {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: rootURL, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        return urls.reduce(into: UInt64(0)) { total, url in
            guard include(url),
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                return
            }
            total += UInt64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
    }

    func append(_ record: Record) throws {
        try append(records: [record])
    }

    func append(records: [Record]) throws {
        try withGenerationLock {
            try refreshUnlocked()
            for record in records {
                let shard = Self.shard(for: record.key)
                let packURL = packURL(for: shard)
                if !fileManager.fileExists(atPath: packURL.path) {
                    try Data().write(to: packURL)
                }
                let handle = try FileHandle(forWritingTo: packURL)
                defer { try? handle.close() }
                let offset = try handle.seekToEnd()
                try handle.write(contentsOf: record.data)
                entries[record.key] = Entry(
                    key: record.key, shard: shard, offset: offset, length: UInt64(record.data.count)
                )
            }
            try saveIndex()
        }
    }

    func remove(keys: [String]) throws {
        try withGenerationLock {
            try refreshUnlocked()
            for key in keys { entries.removeValue(forKey: key) }
            try saveIndex()
        }
    }

    func lookup(_ key: String) throws -> LookupResult {
        try withGenerationLock(exclusive: false) { () throws -> LookupResult in
            try refreshUnlocked()
            return try lookupUnlocked(key)
        }
    }

    func coldScan() throws -> ScanResult {
        try withGenerationLock(exclusive: false) { () throws -> ScanResult in
            try refreshUnlocked()
            var stale = 0
            for entry in entries.values {
                guard let size = try? packSize(for: entry.shard),
                      entry.offset <= size,
                      entry.length <= size - entry.offset else {
                    stale += 1
                    continue
                }
            }
            return .init(
                indexedEntries: entries.count,
                validEntries: entries.count - stale,
                staleEntries: stale
            )
        }
    }

    private func lookupUnlocked(_ key: String) throws -> LookupResult {
        guard let entry = entries[key] else { return .missing }
        guard entry.shard == Self.shard(for: key),
              let size = try? packSize(for: entry.shard),
              entry.offset <= size,
              entry.length <= size - entry.offset,
              let length = Int(exactly: entry.length) else {
            return .stale
        }
        do {
            let handle = try FileHandle(forReadingFrom: packURL(for: entry.shard))
            defer { try? handle.close() }
            try handle.seek(toOffset: entry.offset)
            guard let data = try handle.read(upToCount: length), data.count == length else {
                return .stale
            }
            return .found(data)
        } catch {
            return .stale
        }
    }

    /// Rewrites live values shard by shard and publishes them with the index in one package
    /// transaction. Each shard streams its values into one staged pack a record at a time, so peak
    /// memory is one record plus the index, not every live payload.
    ///
    /// Nothing is read or staged unless `threshold` admits the store's reclaimable bytes.
    ///
    /// Planning and staging run without the generation lock, so writers keep going. Publication takes
    /// the lock and proceeds only if the index is still the one the pass was planned from. Otherwise
    /// the pass plans again from the newer index, so an append or removal that landed meanwhile is
    /// neither dropped nor resurrected. After `optimisticCompactionAttempts` such races the pass plans
    /// and publishes under the lock, so a steady stream of writes cannot starve it.
    ///
    /// Nothing is visible until the transaction commits, so cancellation or an injected interruption
    /// leaves the old index and packs readable. Obsolete packs are removed only after the new index
    /// is committed.
    func compact(
        package: PortableLibraryPackage,
        lease: PortablePackageLease,
        now: Date = Date(),
        threshold: RewriteThreshold = .any,
        isCancelled: @Sendable () -> Bool = { false },
        faultInjector: PortablePackageFaultInjector? = nil,
        afterPlanning: (() throws -> Void)? = nil
    ) throws -> CompactionResult {
        for _ in 0..<Self.optimisticCompactionAttempts {
            try withGenerationLock { try refreshUnlocked() }
            if let declined = declinedResult(for: threshold) { return declined }
            var pass = try planAndStage(
                package: package, lease: lease, now: now,
                isCancelled: isCancelled, faultInjector: faultInjector
            )
            do {
                try afterPlanning?()
            } catch {
                try? pass.transaction.abort()
                throw error
            }
            let published = try withGenerationLock { () throws -> CompactionResult? in
                guard currentIndexStamp() == pass.basis else {
                    try? pass.transaction.abort()
                    return nil
                }
                return try commitLocked(&pass, now: now, isCancelled: isCancelled)
            }
            if let published { return published }
        }

        return try withGenerationLock { () throws -> CompactionResult in
            try refreshUnlocked()
            if let declined = declinedResult(for: threshold) { return declined }
            var pass = try planAndStage(
                package: package, lease: lease, now: now,
                isCancelled: isCancelled, faultInjector: faultInjector
            )
            return try commitLocked(&pass, now: now, isCancelled: isCancelled)
        }
    }

    /// The result for a pass the threshold declines, or nil when the store is worth rewriting.
    private func declinedResult(for threshold: RewriteThreshold) -> CompactionResult? {
        guard !threshold.admits(spaceAccounting) else { return nil }
        let indexed = entries.count
        let bytes = physicalByteCount
        return CompactionResult(
            bytesBefore: bytes, bytesAfter: bytes, indexedEntriesBefore: indexed,
            indexedEntriesAfter: indexed, staleEntriesRemoved: 0, rewritten: false
        )
    }

    /// Streams the live values this instance can resolve into staged replacement packs and stages the
    /// replacement index. Nothing becomes visible until `commitLocked`. Callers that run it outside
    /// the generation lock must publish only if the index is unchanged, which `pass.basis` records.
    private func planAndStage(
        package: PortableLibraryPackage,
        lease: PortablePackageLease,
        now: Date,
        isCancelled: @Sendable () -> Bool,
        faultInjector: PortablePackageFaultInjector?
    ) throws -> CompactionPass {
        let basis = indexStamp
        let indexedBefore = entries.count
        let bytesBefore = physicalByteCount
        let membersByShard = Dictionary(grouping: entries.values, by: \.shard)
        var rebuilt: [String: Entry] = [:]
        var staleEntries = 0
        var transaction = try package.beginTransaction(
            lease: lease, now: now, faultInjector: faultInjector
        )
        do {
            for shard in membersByShard.keys.sorted() {
                let members = membersByShard[shard, default: []].sorted { $0.key < $1.key }
                try transaction.stage(
                    writing: packRelativePath(for: shard), isCancelled: isCancelled
                ) { output in
                    var offset: UInt64 = 0
                    for entry in members {
                        try checkCancellation(isCancelled)
                        guard case .found(let data) = try lookupUnlocked(entry.key) else {
                            staleEntries += 1
                            continue
                        }
                        try output.write(contentsOf: data)
                        rebuilt[entry.key] = Entry(
                            key: entry.key, shard: shard, offset: offset, length: UInt64(data.count)
                        )
                        offset += UInt64(data.count)
                    }
                }
            }
            try checkCancellation(isCancelled)
            try transaction.stage(data: try encodedIndex(rebuilt), at: indexRelativePath)
        } catch {
            try? transaction.abort()
            throw error
        }
        return CompactionPass(
            entries: rebuilt, indexedEntriesBefore: indexedBefore, staleEntriesRemoved: staleEntries,
            bytesBefore: bytesBefore, basis: basis, transaction: transaction
        )
    }

    /// Commits a staged pass and adopts its index. The caller holds the generation lock.
    private func commitLocked(
        _ pass: inout CompactionPass, now: Date, isCancelled: @Sendable () -> Bool
    ) throws -> CompactionResult {
        do {
            try pass.transaction.commit(now: now, isCancelled: isCancelled)
        } catch {
            try? pass.transaction.abort()
            throw error
        }

        // These files contain no values referenced by the newly committed index. Removing them
        // after commit is safe even if the process stops between removals; the next pass retries.
        let liveShards = Set(pass.entries.values.map(\.shard))
        for shard in 0..<256 where !liveShards.contains(shard) {
            let url = packURL(for: shard)
            if fileManager.fileExists(atPath: url.path) {
                try? fileManager.removeItem(at: url)
            }
        }
        entries = pass.entries
        indexStamp = currentIndexStamp()
        return CompactionResult(
            bytesBefore: pass.bytesBefore,
            bytesAfter: physicalByteCount,
            indexedEntriesBefore: pass.indexedEntriesBefore,
            indexedEntriesAfter: pass.entries.count,
            staleEntriesRemoved: pass.staleEntriesRemoved,
            rewritten: true
        )
    }

    private func saveIndex() throws {
        let index = IndexFile(
            schemaVersion: Self.schemaVersion,
            entries: entries.values.sorted { $0.key < $1.key }
        )
        try PackageJSONCoder.encode(index).write(to: indexURL, options: .atomic)
        indexStamp = currentIndexStamp()
    }

    private func encodedIndex(_ values: [String: Entry]) throws -> Data {
        let index = IndexFile(
            schemaVersion: Self.schemaVersion,
            entries: values.values.sorted { $0.key < $1.key }
        )
        return try PackageJSONCoder.encode(index)
    }

    private func packSize(for shard: Int) throws -> UInt64 {
        let values = try packURL(for: shard).resourceValues(forKeys: [.fileSizeKey])
        return UInt64(values.fileSize ?? 0)
    }

    private func packURL(for shard: Int) -> URL {
        rootURL.appendingPathComponent(String(format: "%02x.pack", shard))
    }

    private func packRelativePath(for shard: Int) -> String {
        "Derived/Thumbnails/" + String(format: "%02x.pack", shard)
    }

    private let indexRelativePath = "Derived/Thumbnails/index.json"

    private static func shard(for key: String) -> Int {
        let bytes = Array(key.utf8)
        if bytes.count >= 2,
           let first = hexValue(bytes[0]), let second = hexValue(bytes[1]) {
            return first * 16 + second
        }
        var hash: UInt8 = 216
        for byte in bytes { hash = hash &* 31 &+ byte }
        return Int(hash)
    }

    private static func hexValue(_ byte: UInt8) -> Int? {
        switch byte {
        case 48...57: return Int(byte - 48)
        case 65...70: return Int(byte - 55)
        case 97...102: return Int(byte - 87)
        default: return nil
        }
    }

    private func checkCancellation(_ isCancelled: @Sendable () -> Bool) throws {
        if isCancelled() { throw CancellationError() }
    }
}

/// Coordinates rebuildable package maintenance. The coordinator itself is main-actor isolated,
/// while every filesystem pass is admitted to ImageWorkScheduler's detached package-I/O lane.
@MainActor
final class PortablePackageMaintenance {
    typealias Completion = @MainActor @Sendable (Result<PortablePackageMaintenanceResult, Error>) -> Void

    private let scheduler: ImageWorkScheduler
    private var retryCounts: [ImageWorkScheduler.JobID: Int] = [:]
    private var retryTasks: [ImageWorkScheduler.JobID: Task<Void, Never>] = [:]
    private var isShuttingDown = false
    private(set) var failureLog: [String] = []

    init(scheduler: ImageWorkScheduler) {
        self.scheduler = scheduler
    }

    @discardableResult
    func enqueue(
        packageURL: URL,
        options: PortablePackageMaintenanceOptions = .init(),
        lease: PortablePackageLease? = nil,
        id: ImageWorkScheduler.JobID = .init("portable-package-maintenance"),
        retryLimit: Int = 3,
        completion: @escaping Completion = { _ in }
    ) -> Bool {
        guard !isShuttingDown else { return false }
        let root = packageURL.standardizedFileURL
        let limit = max(0, retryLimit)
        retryTasks[id]?.cancel()
        retryTasks.removeValue(forKey: id)
        retryCounts[id] = 0
        return enqueueAttempt(
            packageURL: root, options: options, lease: lease, id: id, retryLimit: limit,
            completion: completion
        )
    }

    /// Stops delayed scheduler-rejection retries before the owning application tears down its
    /// shared scheduler. A cancelled admitted job is also prevented from creating a new retry.
    func shutdown() {
        isShuttingDown = true
        for task in retryTasks.values { task.cancel() }
        retryTasks.removeAll()
        retryCounts.removeAll()
    }

    @discardableResult
    private func enqueueAttempt(
        packageURL root: URL,
        options: PortablePackageMaintenanceOptions,
        lease: PortablePackageLease?,
        id: ImageWorkScheduler.JobID,
        retryLimit: Int,
        completion: @escaping Completion
    ) -> Bool {
        guard !isShuttingDown else { return false }
        let admitted = scheduler.enqueuePackageIO(
            id: id, lane: .maintenance,
            onTerminal: { [weak self] outcome in
                guard let self else { return }
                if outcome == .rejected {
                    let failure = PortablePackageMaintenanceError.schedulerRejected
                    self.failureLog.append(String(describing: failure))
                    self.scheduleRetry(
                        packageURL: root, options: options, lease: lease, id: id, retryLimit: retryLimit,
                        completion: completion
                    )
                    completion(.failure(failure))
                    return
                }
                guard outcome == .completed || outcome == .cancelled else { return }
                // The detached operation reports its result before the scheduler terminal event.
                // A failed pass is operationally non-critical and is retried through this same
                // lane, with the scheduler remaining free to admit editor work first.
                let failure: Error?
                if let reported = Self.pendingFailures.removeValue(forKey: id) {
                    failure = reported
                } else if outcome == .cancelled {
                    failure = CancellationError()
                } else {
                    failure = nil
                }
                guard let failure else {
                    self.retryCounts.removeValue(forKey: id)
                    return
                }
                self.failureLog.append(String(describing: failure))
                self.scheduleRetry(
                    packageURL: root, options: options, lease: lease, id: id, retryLimit: retryLimit,
                    completion: completion
                )
                completion(.failure(failure))
            },
            operation: { [root, options, lease] in
                do {
                    // The scheduler cancels the detached task when the job is replaced, shut down, or
                    // drained, so the pass observes that between records and releases the lane.
                    let result = try Self.run(
                        at: root, options: options, lease: lease, isCancelled: { Task.isCancelled }
                    )
                    await MainActor.run { completion(.success(result)) }
                } catch {
                    await MainActor.run { Self.pendingFailures[id] = error }
                }
            }
        )
        return admitted
    }

    private func scheduleRetry(
        packageURL root: URL,
        options: PortablePackageMaintenanceOptions,
        lease: PortablePackageLease?,
        id: ImageWorkScheduler.JobID,
        retryLimit: Int,
        completion: @escaping Completion
    ) {
        let attempt = retryCounts[id, default: 0]
        guard attempt < retryLimit, !isShuttingDown else {
            retryCounts.removeValue(forKey: id)
            return
        }
        retryCounts[id] = attempt + 1

        // A rejection means another package-I/O job is occupying the admission window. Let the
        // scheduler drain before trying again; immediate recursion would exhaust retryLimit while
        // the queue is still full and would turn contention into a permanent no-op.
        retryTasks[id]?.cancel()
        retryTasks[id] = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(50))
            } catch {
                return
            }
            guard let self, !self.isShuttingDown else { return }
            self.retryTasks.removeValue(forKey: id)
            _ = self.enqueueAttempt(
                packageURL: root, options: options, lease: lease, id: id, retryLimit: retryLimit,
                completion: completion
            )
        }
    }

    private static var pendingFailures: [ImageWorkScheduler.JobID: Error] = [:]

    /// Runs one maintenance attempt synchronously. Callers normally use `enqueue`; this seam is
    /// also useful to command-line maintenance and deterministic fault-injection tests.
    @discardableResult
    nonisolated static func run(
        at packageURL: URL,
        options: PortablePackageMaintenanceOptions = .init(),
        now: Date = Date(),
        lease: PortablePackageLease? = nil,
        isCancelled: @Sendable () -> Bool = { false }
    ) throws -> PortablePackageMaintenanceResult {
        try checkCancellation(isCancelled)
        let root = packageURL.standardizedFileURL
        let activeLease = try lease ?? PortablePackageLease.acquire(at: root)
        let ownsLease = lease == nil
        defer {
            if ownsLease { try? activeLease.release() }
        }
        // Package-wide recovery replays every uncommitted journal and removes all staging, so it is
        // only safe for an exclusive owner. A pass that just acquired the lease is one. A pass given
        // a session's lease is not: that session may have a transaction in flight, staged or
        // mid-publication, which this pass must not roll back. Sessions recover at open instead.
        if ownsLease { _ = try PortablePackageTransaction.recover(at: root) }
        try sweepOrphanedMaintenanceQuarantine(
            at: root, lease: activeLease, now: now, faultInjector: options.faultInjector,
            isCancelled: isCancelled
        )
        let package = try PortableLibraryPackage.open(at: root)
        let revisions = try compactRevisions(
            in: package, lease: activeLease, policy: options.policy,
            now: now, isCancelled: isCancelled, faultInjector: options.faultInjector
        )
        try checkCancellation(isCancelled)
        let thumbnailStore = try PortablePackagePackedThumbnailStore(
            at: root.appendingPathComponent("Derived/Thumbnails", isDirectory: true)
        )
        let thumbnailResult = try thumbnailStore.compact(
            package: package, lease: activeLease, now: now,
            threshold: options.policy.thumbnailRewriteThreshold,
            isCancelled: isCancelled, faultInjector: options.faultInjector
        )
        return PortablePackageMaintenanceResult(
            revisions: revisions,
            thumbnails: .init(
                bytesBefore: thumbnailResult.bytesBefore,
                bytesAfter: thumbnailResult.bytesAfter,
                indexedEntriesBefore: thumbnailResult.indexedEntriesBefore,
                indexedEntriesAfter: thumbnailResult.indexedEntriesAfter,
                staleEntriesRemoved: thumbnailResult.staleEntriesRemoved,
                rewritten: thumbnailResult.rewritten
            )
        )
    }

    /// Removes quarantine directories left by a process that stopped after the revision move
    /// committed but before its journaled cleanup transaction completed. This runs before the
    /// current pass creates a fresh UUID, so an interrupted run cannot accumulate one directory
    /// per launch forever.
    private nonisolated static func sweepOrphanedMaintenanceQuarantine(
        at root: URL,
        lease: PortablePackageLease,
        now: Date,
        faultInjector: PortablePackageFaultInjector?,
        isCancelled: @Sendable () -> Bool
    ) throws {
        let maintenanceRoot = root.appendingPathComponent(
            "Recovery/Quarantine/Maintenance", isDirectory: true
        )
        guard FileManager.default.fileExists(atPath: maintenanceRoot.path) else { return }
        let directories = try FileManager.default.contentsOfDirectory(
            at: maintenanceRoot, includingPropertiesForKeys: [.isDirectoryKey]
        ).filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
        guard !directories.isEmpty else { return }

        var transaction = try PortablePackageTransaction.begin(
            at: root, lease: lease, now: now, faultInjector: faultInjector
        )
        do {
            for directory in directories {
                try checkCancellation(isCancelled)
                try transaction.stageRemoval(
                    at: "Recovery/Quarantine/Maintenance/\(directory.lastPathComponent)"
                )
            }
            try transaction.commit(now: now, isCancelled: isCancelled)
        } catch {
            try? transaction.abort()
            throw error
        }
    }

    private nonisolated static func compactRevisions(
        in package: PortableLibraryPackage,
        lease: PortablePackageLease,
        policy: PortablePackageMaintenancePolicy,
        now: Date,
        isCancelled: @Sendable () -> Bool,
        faultInjector: PortablePackageFaultInjector?
    ) throws -> PortablePackageRevisionCompactionResult {
        var assetsScanned = 0
        var before = 0
        var after = 0
        var removed = 0

        for shard in PortableLibraryPackage.allShards {
            try checkCancellation(isCancelled)
            let membership = try package.readMembershipShard(shard)
            for entry in membership.entries where !entry.isTombstone {
                try checkCancellation(isCancelled)
                let record = try package.readAssetRecord(for: entry.assetID)
                let pointers = record.editHistory.edits
                assetsScanned += 1
                before += pointers.count
                let protected = Set(pointers.map(\.revision).filter {
                    $0 == record.editHistory.currentRevision
                        || policy.isProtected($0, for: entry.assetID)
                })
                let newest = Set(
                    pointers.sorted { $0.revision > $1.revision }
                        .prefix(policy.maximumEditRevisions).map(\.revision)
                )
                let retained = protected.union(newest)
                let stale = pointers.filter { !retained.contains($0.revision) }
                guard !stale.isEmpty else {
                    after += pointers.count
                    continue
                }

                // Current pointers carry snapshot state in asset.json. For older package records
                // that predate the field, retain the historical sidecar lookup only when this
                // asset actually needs compaction.
                let namedSnapshots = Set(try pointers.compactMap { pointer in
                    if pointer.isNamedSnapshot == true { return pointer.revision }
                    guard pointer.isNamedSnapshot == nil else { return nil }
                    return try package.readEditRevision(for: entry.assetID, revision: pointer.revision)
                        .snapshotName == nil ? nil : pointer.revision
                })
                let retainedWithSnapshots = retained.union(namedSnapshots)
                let staleWithSnapshots = pointers.filter {
                    !retainedWithSnapshots.contains($0.revision)
                }
                guard !staleWithSnapshots.isEmpty else {
                    after += pointers.count
                    continue
                }

                // Planning above is read-only. Revalidation and publication form one mutation
                // under the writer lock, so an edit commit cannot land between them.
                let published = try publishRevisionCompaction(
                    assetID: entry.assetID, shard: shard, planned: record,
                    retained: retainedWithSnapshots, stale: staleWithSnapshots,
                    package: package, lease: lease, now: now,
                    isCancelled: isCancelled, faultInjector: faultInjector
                )
                guard let retainedCount = published else {
                    // An edit commit published a newer record after this scan. Skipping keeps its
                    // pointer; the next pass plans again from the current history.
                    after += pointers.count
                    continue
                }
                after += retainedCount
                removed += staleWithSnapshots.count
            }
        }
        return .init(
            assetsScanned: assetsScanned, revisionsBefore: before,
            revisionsAfter: after, revisionsRemoved: removed
        )
    }

    /// Revalidates one asset's compaction plan and publishes it, all under the writer mutation lock
    /// that edit commits hold. Returns the number of revisions retained, or nil when the asset's
    /// history changed since `planned` was read, in which case nothing is written.
    ///
    /// The quarantine move and the asset record that drops the pointers publish in one transaction.
    /// The quarantine removal is a second journaled transaction that touches no asset state, and it
    /// stays under the same hold so each asset's compaction completes before the next edit proceeds.
    private nonisolated static func publishRevisionCompaction(
        assetID: PortablePhotoAssetID,
        shard: String,
        planned: PortablePackageAssetRecord,
        retained: Set<UInt64>,
        stale: [PortablePackageEditPointer],
        package: PortableLibraryPackage,
        lease: PortablePackageLease,
        now: Date,
        isCancelled: @Sendable () -> Bool,
        faultInjector: PortablePackageFaultInjector?
    ) throws -> Int? {
        try lease.withWriterMutationLock { () throws -> Int? in
            let latest = try package.readAssetRecord(for: assetID)
            let unchanged = latest.currentRevision == planned.currentRevision
                && latest.editHistory == planned.editHistory
            guard unchanged else { return nil }
            let quarantinePrefix = "Recovery/Quarantine/Maintenance/\(UUID().uuidString)"
            var updated = latest
            updated.editHistory.edits = latest.editHistory.edits.filter {
                retained.contains($0.revision)
            }
            var transaction = try package.beginTransaction(
                lease: lease, now: now, faultInjector: faultInjector
            )
            do {
                for pointer in stale {
                    try transaction.stageMove(
                        from: pointer.relativePath,
                        to: "\(quarantinePrefix)/\(pointer.revision).json"
                    )
                    if let xmp = pointer.xmpRelativePath {
                        try transaction.stageMove(
                            from: xmp,
                            to: "\(quarantinePrefix)/\(pointer.revision).xmp"
                        )
                    }
                }
                try transaction.stage(
                    data: try package.encodedAssetRecord(updated),
                    at: "Assets/\(shard)/\(assetID.raw)/asset.json"
                )
                try transaction.commit(now: now, isCancelled: isCancelled)
            } catch {
                try? transaction.abort()
                throw error
            }
            // The quarantine directory only exists on disk once the move above has published,
            // so its permanent removal is staged as its own follow-up transaction — the same
            // journaled `stageRemoval` primitive `PortablePackageTrash.reclaimSpace` uses. That
            // keeps cleanup crash-safe and idempotent instead of a best-effort delete that could
            // leak an orphaned quarantine directory if the process stops right after `commit`.
            var removalTransaction = try package.beginTransaction(
                lease: lease, now: now, faultInjector: faultInjector
            )
            do {
                try removalTransaction.stageRemoval(at: quarantinePrefix)
                try removalTransaction.commit(now: now, isCancelled: isCancelled)
            } catch {
                try? removalTransaction.abort()
                throw error
            }
            return updated.editHistory.edits.count
        }
    }

    private nonisolated static func checkCancellation(
        _ isCancelled: @Sendable () -> Bool
    ) throws {
        if isCancelled() { throw CancellationError() }
    }
}
