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
    case passAlreadyFinished

    var description: String {
        switch self {
        case .schedulerRejected:
            return "Portable package maintenance was rejected because the package-I/O scheduler is full"
        case .passAlreadyFinished:
            return "Portable package maintenance was advanced after it had already finished"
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
    /// Live payload bytes read from the packs while planning the rewrite. Zero when declined.
    let bytesRead: UInt64
    /// Bytes staged for the replacement packs and index. Zero when declined.
    let bytesWritten: UInt64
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
        /// Live payload bytes read from the old packs, counted as the lookups return them.
        let bytesRead: UInt64
        /// Bytes of the staged replacement packs and index, counted as each staged file is written.
        let bytesWritten: UInt64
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
        let bytesRead: UInt64
        let bytesWritten: UInt64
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

    /// Live payload length per key, so a retention budget can choose victims by bytes without
    /// reading any pack data.
    var liveEntryByteCounts: [String: UInt64] {
        entries.mapValues(\.length)
    }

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
            indexedEntriesAfter: indexed, staleEntriesRemoved: 0, rewritten: false,
            bytesRead: 0, bytesWritten: 0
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
        var bytesRead: UInt64 = 0
        var bytesWritten: UInt64 = 0
        var transaction = try package.beginTransaction(
            lease: lease, now: now, faultInjector: faultInjector
        )
        do {
            for shard in membersByShard.keys.sorted() {
                let members = membersByShard[shard, default: []].sorted { $0.key < $1.key }
                let staged = try transaction.stage(
                    writing: packRelativePath(for: shard), isCancelled: isCancelled
                ) { output in
                    var offset: UInt64 = 0
                    for entry in members {
                        try checkCancellation(isCancelled)
                        guard case .found(let data) = try lookupUnlocked(entry.key) else {
                            staleEntries += 1
                            continue
                        }
                        bytesRead += UInt64(data.count)
                        try output.write(contentsOf: data)
                        rebuilt[entry.key] = Entry(
                            key: entry.key, shard: shard, offset: offset, length: UInt64(data.count)
                        )
                        offset += UInt64(data.count)
                    }
                }
                bytesWritten += staged.byteCount
            }
            try checkCancellation(isCancelled)
            bytesWritten += try transaction.stage(
                data: try encodedIndex(rebuilt), at: indexRelativePath
            ).byteCount
        } catch {
            try? transaction.abort()
            throw error
        }
        return CompactionPass(
            entries: rebuilt, indexedEntriesBefore: indexedBefore, staleEntriesRemoved: staleEntries,
            bytesBefore: bytesBefore, bytesRead: bytesRead, bytesWritten: bytesWritten,
            basis: basis, transaction: transaction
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
            rewritten: true,
            bytesRead: pass.bytesRead,
            bytesWritten: pass.bytesWritten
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

/// The position a maintenance pass resumes from. A cursor is produced only at a unit boundary, where the
/// pass holds no package transaction, so a pass resumed from it does the same work as one that never
/// stopped.
struct PortablePackageMaintenanceCursor: Sendable, Equatable {
    fileprivate enum Position: Sendable, Equatable {
        case quarantineSweep
        /// The next membership shard to scan, as an index into `PortableLibraryPackage.allShards`.
        case revisions(nextShard: Int)
        case thumbnails
        case finished
    }

    /// Revision-compaction counts accumulated over the units already completed.
    fileprivate struct RevisionTotals: Sendable, Equatable {
        var assetsScanned = 0
        var before = 0
        var after = 0
        var removed = 0
    }

    fileprivate var position: Position = .quarantineSweep
    fileprivate var revisions = RevisionTotals()

    /// A pass that has completed no units.
    static let start = Self()
}

/// One maintenance pass, advanced one bounded unit per `advance` call.
///
/// A unit is the smallest span after which a competing package writer may run:
/// - the quarantine sweep, which is one committed transaction;
/// - one membership shard of revision compaction, where each publication commits before the unit returns;
/// - the thumbnail rewrite. Its replacement packs stay staged in one transaction until every shard is
///   written, so the rewrite cannot be split without holding that transaction open across calls. It is
///   therefore one unit, and the longest one a pass runs.
///
/// Stopping after any unit and resuming later from `cursor`, with a new run over the same package, does
/// the same work as an uninterrupted pass.
final class PortablePackageMaintenanceRun {
    enum Step: Sendable, Equatable {
        case unit
        case finished(PortablePackageMaintenanceResult)
    }

    private let root: URL
    private let package: PortableLibraryPackage
    private let lease: PortablePackageLease
    private var ownsLease: Bool
    private let now: Date
    private let options: PortablePackageMaintenanceOptions
    private(set) var cursor: PortablePackageMaintenanceCursor

    /// Opens the package for one pass. A nil `lease` makes the pass acquire one for its own life and run
    /// package-wide recovery first, which is safe only for that exclusive owner. A caller's lease may have
    /// a transaction in flight, so a pass given one leaves recovery to the session that holds it.
    init(
        at packageURL: URL,
        options: PortablePackageMaintenanceOptions = .init(),
        now: Date = Date(),
        lease: PortablePackageLease? = nil,
        cursor: PortablePackageMaintenanceCursor = .start
    ) throws {
        let root = packageURL.standardizedFileURL
        let ownsLease = lease == nil
        let activeLease = try lease ?? PortablePackageLease.acquire(at: root)
        let package: PortableLibraryPackage
        do {
            if ownsLease { _ = try PortablePackageTransaction.recover(at: root) }
            // The revision units read each membership shard themselves, so the eager shard scan in
            // `open(at:)` would only repeat that work, as one step before the first unit boundary.
            package = try PortableLibraryPackage.openForQuery(at: root)
        } catch {
            if ownsLease { try? activeLease.release() }
            throw error
        }
        self.root = root
        self.package = package
        self.lease = activeLease
        self.ownsLease = ownsLease
        self.now = now
        self.options = options
        self.cursor = cursor
    }

    /// Releases the lease this run acquired, once. A lease the caller passed in stays with the caller.
    func finish() {
        guard ownsLease else { return }
        ownsLease = false
        try? lease.release()
    }

    /// Runs exactly one unit. `isCancelled` is checked before the unit starts and between its records.
    func advance(isCancelled: @Sendable () -> Bool) throws -> Step {
        try Self.checkCancellation(isCancelled)
        switch cursor.position {
        case .quarantineSweep:
            try sweepOrphanedMaintenanceQuarantine(isCancelled: isCancelled)
            cursor.position = .revisions(nextShard: 0)
            return .unit
        case .revisions(let shardIndex):
            let shards = PortableLibraryPackage.allShards
            try compactRevisions(inShard: shards[shardIndex], isCancelled: isCancelled)
            cursor.position = shardIndex + 1 < shards.count
                ? .revisions(nextShard: shardIndex + 1)
                : .thumbnails
            return .unit
        case .thumbnails:
            let store = try PortablePackagePackedThumbnailStore(
                at: root.appendingPathComponent("Derived/Thumbnails", isDirectory: true)
            )
            let thumbnails = try store.compact(
                package: package, lease: lease, now: now,
                threshold: options.policy.thumbnailRewriteThreshold,
                isCancelled: isCancelled, faultInjector: options.faultInjector
            )
            cursor.position = .finished
            return .finished(PortablePackageMaintenanceResult(
                revisions: .init(
                    assetsScanned: cursor.revisions.assetsScanned,
                    revisionsBefore: cursor.revisions.before,
                    revisionsAfter: cursor.revisions.after,
                    revisionsRemoved: cursor.revisions.removed
                ),
                thumbnails: .init(
                    bytesBefore: thumbnails.bytesBefore,
                    bytesAfter: thumbnails.bytesAfter,
                    indexedEntriesBefore: thumbnails.indexedEntriesBefore,
                    indexedEntriesAfter: thumbnails.indexedEntriesAfter,
                    staleEntriesRemoved: thumbnails.staleEntriesRemoved,
                    rewritten: thumbnails.rewritten,
                    bytesRead: thumbnails.bytesRead,
                    bytesWritten: thumbnails.bytesWritten
                )
            ))
        case .finished:
            throw PortablePackageMaintenanceError.passAlreadyFinished
        }
    }

    /// Removes quarantine directories left by a process that stopped after the revision move
    /// committed but before its journaled cleanup transaction completed. This runs before the
    /// current pass creates a fresh UUID, so an interrupted run cannot accumulate one directory
    /// per launch forever.
    private func sweepOrphanedMaintenanceQuarantine(isCancelled: @Sendable () -> Bool) throws {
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
            at: root, lease: lease, now: now, faultInjector: options.faultInjector
        )
        do {
            for directory in directories {
                try Self.checkCancellation(isCancelled)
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

    /// Scans one membership shard and publishes the revision compaction of each asset that has stale
    /// pointers. Each publication is its own transaction, so none is open when this returns.
    private func compactRevisions(inShard shard: String, isCancelled: @Sendable () -> Bool) throws {
        let policy = options.policy
        let membership = try package.readMembershipShard(shard)
        for entry in membership.entries where !entry.isTombstone {
            try Self.checkCancellation(isCancelled)
            let record = try package.readAssetRecord(for: entry.assetID)
            let pointers = record.editHistory.edits
            cursor.revisions.assetsScanned += 1
            cursor.revisions.before += pointers.count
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
                cursor.revisions.after += pointers.count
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
                cursor.revisions.after += pointers.count
                continue
            }

            // Planning above is read-only. Revalidation and publication form one mutation
            // under the writer lock, so an edit commit cannot land between them.
            let published = try Self.publishRevisionCompaction(
                assetID: entry.assetID, shard: shard, planned: record,
                retained: retainedWithSnapshots, stale: staleWithSnapshots,
                package: package, lease: lease, now: now,
                isCancelled: isCancelled, faultInjector: options.faultInjector
            )
            guard let retainedCount = published else {
                // An edit commit published a newer record after this scan. Skipping keeps its
                // pointer; the next pass plans again from the current history.
                cursor.revisions.after += pointers.count
                continue
            }
            cursor.revisions.after += retainedCount
            cursor.revisions.removed += staleWithSnapshots.count
        }
    }

    /// Revalidates one asset's compaction plan and publishes it, all under the writer mutation lock
    /// that edit commits hold. Returns the number of revisions retained, or nil when the asset's
    /// history changed since `planned` was read, in which case nothing is written.
    ///
    /// The quarantine move and the asset record that drops the pointers publish in one transaction.
    /// The quarantine removal is a second journaled transaction that touches no asset state, and it
    /// stays under the same hold so each asset's compaction completes before the next edit proceeds.
    private static func publishRevisionCompaction(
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

    private static func checkCancellation(_ isCancelled: @Sendable () -> Bool) throws {
        if isCancelled() { throw CancellationError() }
    }
}

/// Coordinates rebuildable package maintenance. The coordinator itself is main-actor isolated,
/// while every filesystem unit is admitted to ImageWorkScheduler's detached package-I/O lane.
///
/// A pass gives the lane up between units when package work is waiting. It resumes from its cursor
/// behind that work, so a waiting writer waits for one unit rather than for the whole pass.
@MainActor
final class PortablePackageMaintenance {
    typealias Completion = @MainActor @Sendable (Result<PortablePackageMaintenanceResult, Error>) -> Void

    /// Carries the cursor out of a detached operation that stopped to yield the lane.
    @MainActor
    private final class YieldSlot {
        var cursor: PortablePackageMaintenanceCursor?
    }

    private let scheduler: ImageWorkScheduler
    private var retryCounts: [ImageWorkScheduler.JobID: Int] = [:]
    private var retryTasks: [ImageWorkScheduler.JobID: Task<Void, Never>] = [:]
    private var isShuttingDown = false
    private(set) var failureLog: [String] = []
    /// Times a pass gave the lane up between units because package work was waiting.
    private(set) var yieldCount = 0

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
            cursor: .start, completion: completion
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
        cursor: PortablePackageMaintenanceCursor,
        completion: @escaping Completion
    ) -> Bool {
        guard !isShuttingDown else { return false }
        let yielded = YieldSlot()
        let scheduler = self.scheduler
        let admitted = scheduler.enqueuePackageIO(
            id: id, lane: .maintenance,
            onTerminal: { [weak self] outcome in
                guard let self else { return }
                if outcome == .rejected {
                    let failure = PortablePackageMaintenanceError.schedulerRejected
                    self.failureLog.append(String(describing: failure))
                    // The queue was full, so this attempt never started and keeps its cursor.
                    self.scheduleRetry(
                        packageURL: root, options: options, lease: lease, id: id, retryLimit: retryLimit,
                        cursor: cursor, completion: completion
                    )
                    completion(.failure(failure))
                    return
                }
                // A pass that gave the lane up between units resumes behind the package work that
                // claimed it. The scheduler admits that work first because it outranks maintenance.
                if outcome == .completed, let next = yielded.cursor {
                    self.yieldCount += 1
                    // Shutdown refuses the continuation, so report it as a cancelled pass, as every
                    // other shutdown path does.
                    guard !self.isShuttingDown else {
                        completion(.failure(CancellationError()))
                        return
                    }
                    self.enqueueAttempt(
                        packageURL: root, options: options, lease: lease, id: id, retryLimit: retryLimit,
                        cursor: next, completion: completion
                    )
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
                // A failed attempt restarts from the top: a cursor records only units that completed,
                // and the failed unit may have left partial state behind it.
                self.scheduleRetry(
                    packageURL: root, options: options, lease: lease, id: id, retryLimit: retryLimit,
                    cursor: .start, completion: completion
                )
                completion(.failure(failure))
            },
            operation: { [root, options, lease, cursor, yielded, scheduler] in
                do {
                    // Cancelled before it starts, the pass takes no lease and touches no journal.
                    if Task.isCancelled { throw CancellationError() }
                    let pass = try PortablePackageMaintenanceRun(
                        at: root, options: options, lease: lease, cursor: cursor
                    )
                    defer { pass.finish() }
                    while true {
                        // The scheduler cancels the detached task when the job is replaced, shut down, or
                        // drained, so each unit observes that before it starts and releases the lane.
                        switch try pass.advance(isCancelled: { Task.isCancelled }) {
                        case .finished(let result):
                            // Release the lease before the caller hears about the pass, as the
                            // synchronous `run` does.
                            pass.finish()
                            await MainActor.run { completion(.success(result)) }
                            return
                        case .unit:
                            // Yield only when another package-I/O job is queued. The scheduler is
                            // main-actor isolated, so the check hops there.
                            guard await MainActor.run(body: { scheduler.pendingPackageIOCount > 0 }) else {
                                continue
                            }
                            let next = pass.cursor
                            await MainActor.run { yielded.cursor = next }
                            return
                        }
                    }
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
        cursor: PortablePackageMaintenanceCursor,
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
                cursor: cursor, completion: completion
            )
        }
    }

    private static var pendingFailures: [ImageWorkScheduler.JobID: Error] = [:]

    /// Runs one maintenance pass to completion synchronously. Callers normally use `enqueue`, which
    /// yields the lane between units; this seam is for command-line maintenance and deterministic
    /// fault-injection tests.
    @discardableResult
    nonisolated static func run(
        at packageURL: URL,
        options: PortablePackageMaintenanceOptions = .init(),
        now: Date = Date(),
        lease: PortablePackageLease? = nil,
        isCancelled: @Sendable () -> Bool = { false }
    ) throws -> PortablePackageMaintenanceResult {
        // Checked before the pass takes a lease, so a pre-cancelled pass touches nothing.
        if isCancelled() { throw CancellationError() }
        let pass = try PortablePackageMaintenanceRun(at: packageURL, options: options, now: now, lease: lease)
        defer { pass.finish() }
        while true {
            if case .finished(let result) = try pass.advance(isCancelled: isCancelled) { return result }
        }
    }
}
