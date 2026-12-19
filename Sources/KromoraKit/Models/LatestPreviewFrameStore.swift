import CoreGraphics
import CryptoKit
import Darwin
import Foundation

/// Durable store for the latest presented 2048 px preview of each photo.
///
/// One atomically replaced `<asset-hash>.kframe` envelope exists per asset, so the most recent
/// presentation is what a relaunch shows and the store's budget is not spent on superseded edits.
/// The file name derives from the portable asset UUID only — never a path, URL, or fingerprint —
/// so a source replacement overwrites its own predecessor instead of accumulating beside it.
///
/// Construction performs no I/O. The first operation loads a size/recency index off the main
/// actor; later writes maintain it incrementally. Any damage is scoped to one entry: a corrupt
/// file is removed and reported as a miss, a file in an unsupported container version is ignored
/// until it is replaced, and nothing here ever wipes the directory.
actor LatestPreviewFrameStore {
    static let defaultCapBytes: Int64 = 1_000_000_000
    static let canonicalLongEdge = FrameClassifier.previewLongEdge
    /// Background warming stops with 10% of the preview budget still free. The margin lets a
    /// single warm frame finish without driving normal LRU writes into visible records.
    static let warmingLowWaterFraction: Int64 = 9
    static let warmingLowWaterDivisor: Int64 = 10
    /// Maximum time a settled canonical preview may wait in the store's write queue.
    static let maxSettleToDiskDelay: Duration = .seconds(2)
    /// A hit moves recency in memory immediately, but rewrites the file's modification date (the
    /// recency the next launch reads back) only once that date is this far behind. Repeated hits on
    /// a warm frame therefore cost no metadata writes, and a relaunch recovers recency to within
    /// this interval.
    static let recencyPersistInterval: TimeInterval = 300
    /// At most one failure report per interval. Failures between reports are still counted, and
    /// the next report says how many it summarizes, so a full cache does not log once per frame.
    static let writeFailureReportInterval: Duration = .seconds(60)

    /// A decoded frame. The JPEG is decoded inside the actor so presentation never pays for it on
    /// the main actor.
    struct Hit: Sendable {
        let frame: PresentationFrame
        let image: CGImage
    }

    private struct Entry {
        var size: Int64
        /// Recency for eviction in this process.
        var lastAccess: Date
        /// The modification date last written to the file, which is what a relaunch reads back.
        var persistedAccess: Date
    }

    private struct PendingWrite {
        let deadlineID: UInt64
        let deadline: ContinuousClock.Instant
        let frame: PresentationFrame
        /// The complete envelope, once encoded. Admission measures it and the write reuses it.
        var envelope: Data? = nil
        let token: UInt64
        let task: Task<Void, Never>
        let deadlineTask: Task<Void, Never>
    }

    private let directory: URL
    private let capBytes: Int64
    private let workScheduler: ImageWorkScheduler?
    private let beforeAtomicReplace: (@Sendable (URL, URL) throws -> Void)?
    private let placeholderSweepJobID = ImageWorkScheduler.JobID(
        "placeholder-preview-sweep-\(UUID().uuidString)"
    )
    private var entries: [String: Entry] = [:]
    private var totalBytes: Int64 = 0
    private var didLoadIndex = false
    private var lastReadWasPlaceholder = false
    private var pinned: Set<String> = []
    private var pendingWrites: [String: PendingWrite] = [:]
    private var nextWriteToken: UInt64 = 0
    private var legacyCleanupTask: Task<Void, Never>?
    private var placeholderSweepScheduled = false
    private var placeholderSweepHasMore = false
    private var placeholderSweepCompletedPass = false
    private var placeholderSweepKeys: [String] = []
    private var placeholderSweepCursor = 0
    private(set) var placeholderSweepFilesExamined = 0
    private(set) var placeholderSweepLargestBatch = 0
    var placeholderSweepIsScheduled: Bool { placeholderSweepScheduled }
    private(set) var placeholderWritesSkipped = 0
    /// Cumulative record of writes that did not reach disk. Failures never reach the caller. This
    /// record and its rate-limited log report are how a full or read-only cache is diagnosed.
    private(set) var writeDiagnostics = PreviewCacheWriteDiagnostics()
    /// The error from the last failed directory load, so a write that could not start says why.
    private var lastIndexLoadError: (any Error)?

    init(
        directory: URL, capBytes: Int64 = LatestPreviewFrameStore.defaultCapBytes,
        workScheduler: ImageWorkScheduler? = nil,
        beforeAtomicReplace: (@Sendable (URL, URL) throws -> Void)? = nil
    ) {
        self.directory = directory
        self.capBytes = max(0, capBytes)
        self.workScheduler = workScheduler
        self.beforeAtomicReplace = beforeAtomicReplace
    }

    nonisolated static func packageDirectory(for packageURL: URL) -> URL {
        KromoraStorage.packageDerivedDirectory(named: "Previews", under: packageURL)
    }

    // MARK: Reads

    /// The stored frame for `identity`'s asset, whatever source revision it was made from. The
    /// caller classifies it; this store only guarantees the bytes are a well-formed frame for the
    /// same asset.
    func read(for identity: PortablePhotoIdentity) -> Hit? {
        lastReadWasPlaceholder = false
        guard loadIndex(), let hash = Self.assetHash(identity.assetID), entries[hash] != nil
        else { return nil }
        let url = fileURL(forHash: hash)
        let fileIdentity = Self.fileIdentity(at: url)
        do {
            let frame = try PresentationFrameEnvelope.read(
                from: url, expectedAssetID: identity.assetID
            )
            if Self.hasPlaceholderIdentity(frame) {
                lastReadWasPlaceholder = true
                removeIfSameFile(
                    url, hash: hash, metadata: frame.metadata, fileIdentity: fileIdentity
                )
                return nil
            }
            guard frame.kind == .preview2048 else { return nil }
            let image = try PresentationFrameEnvelope.decodeRaster(of: frame)
            touch(hash)
            return Hit(frame: frame, image: image)
        } catch {
            discardIfDamaged(error, hash: hash)
            return nil
        }
    }

    func readWithOutcome(for identity: PortablePhotoIdentity) -> (hit: Hit?, corrupt: Bool) {
        let existed = loadIndex()
            && Self.assetHash(identity.assetID).map { entries[$0] != nil } == true
        let hit = read(for: identity)
        let isMissing: Bool
        if case .none = hit { isMissing = true } else { isMissing = false }
        return (hit, existed && isMissing && !lastReadWasPlaceholder)
    }

    /// Metadata only, for callers that need to know what is stored without paying to decode it.
    func metadata(for identity: PortablePhotoIdentity) -> PresentationFrameMetadata? {
        guard loadIndex(), let hash = Self.assetHash(identity.assetID), entries[hash] != nil
        else { return nil }
        let url = fileURL(forHash: hash)
        let fileIdentity = Self.fileIdentity(at: url)
        do {
            let frame = try PresentationFrameEnvelope.read(
                from: url, expectedAssetID: identity.assetID,
                includeRaster: false
            )
            guard !Self.hasPlaceholderIdentity(frame) else {
                removeIfSameFile(url, hash: hash, metadata: frame.metadata, fileIdentity: fileIdentity)
                return nil
            }
            return frame.metadata
        } catch {
            discardIfDamaged(error, hash: hash)
            return nil
        }
    }

    func contains(_ identity: PortablePhotoIdentity) -> Bool {
        guard loadIndex(), let hash = Self.assetHash(identity.assetID) else { return false }
        return entries[hash] != nil
    }

    var currentSizeBytes: Int64 {
        _ = loadIndex()
        return totalBytes
    }

    var warmingLowWaterMarkBytes: Int64 {
        capBytes * Self.warmingLowWaterFraction / Self.warmingLowWaterDivisor
    }

    /// Include queued writes so a burst of visible frames cannot make a seemingly available
    /// background slot overcommit the preview budget.
    func isBelowWarmingLowWaterMark() -> Bool {
        guard loadIndex() else { return false }
        return totalBytes + pendingWriteBytes() < warmingLowWaterMarkBytes
    }

    // MARK: Writes

    /// Queue a serialized write. A later write for the same asset supersedes one that has not
    /// reached the filesystem yet, so a burst of settles leaves one file write, not one per tick.
    func enqueueWrite(_ frame: PresentationFrame) {
        enqueue(frame, envelope: nil)
    }

    private func enqueue(_ frame: PresentationFrame, envelope: Data?) {
        guard !Self.hasPlaceholderIdentity(frame) else {
            placeholderWritesSkipped += 1
            KromoraObservability.event(.frameWriteSkippedPlaceholder)
            return
        }
        guard frame.kind == .preview2048,
              let hash = Self.assetHash(frame.identity.assetID) else { return }
        let previous = pendingWrites[hash]
        previous?.task.cancel()
        nextWriteToken &+= 1
        let token = nextWriteToken
        let deadlineID = previous?.deadlineID ?? token
        let deadline = previous?.deadline
            ?? ContinuousClock.now.advanced(by: Self.maxSettleToDiskDelay)

        let deadlineTask: Task<Void, Never>
        if let previous {
            deadlineTask = previous.deadlineTask
        } else {
            deadlineTask = Task(priority: .userInitiated) { [weak self] in
                let remaining = max(.zero, ContinuousClock.now.duration(to: deadline))
                do { try await ContinuousClock().sleep(for: remaining) } catch { return }
                guard !Task.isCancelled, let self else { return }
                await self.writeLatestPendingWrite(hash: hash, deadlineID: deadlineID)
            }
        }
        let task = Task(priority: .userInitiated) { [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            await self.writePendingWrite(hash: hash, token: token)
        }
        pendingWrites[hash] = PendingWrite(
            deadlineID: deadlineID, deadline: deadline, frame: frame, envelope: envelope,
            token: token, task: task, deadlineTask: deadlineTask
        )
    }

    /// Admit a warmer frame only when its complete envelope fits below the low-water mark. This
    /// check and admission share the store actor turn, so warming never relies on later eviction.
    /// The envelope encoded for the check is the one queued, so an admitted frame is encoded once.
    func enqueueWarmWrite(_ frame: PresentationFrame) -> Bool {
        guard !Self.hasPlaceholderIdentity(frame), frame.kind == .preview2048,
              let hash = Self.assetHash(frame.identity.assetID),
              let encoded = try? PresentationFrameEnvelope.encode(frame), loadIndex()
        else { return false }
        // The frame being replaced is excluded from the queued total, so its bytes are never
        // measured only to be subtracted.
        let pendingBytes = pendingWriteBytes(excluding: hash)
        let replacedStoredBytes = entries[hash]?.size ?? 0
        guard totalBytes - replacedStoredBytes + pendingBytes + Int64(encoded.count)
                <= warmingLowWaterMarkBytes
        else { return false }
        enqueue(frame, envelope: encoded)
        return true
    }

    func cancelPendingWrites() {
        for pending in pendingWrites.values {
            pending.task.cancel()
            pending.deadlineTask.cancel()
        }
        pendingWrites.removeAll()
    }

    /// Wait until every queued write has reached the filesystem.
    func waitForPendingWrites() async {
        for task in pendingWrites.values.flatMap({ [$0.task, $0.deadlineTask] }) {
            await task.value
        }
    }

    /// Wait for the lazy legacy cleanup started by the index load, if any.
    func waitForLegacyCleanup() async {
        _ = loadIndex()
        await legacyCleanupTask?.value
    }

    /// Processes one bounded batch. Production cleanup is admitted through the shared scheduler;
    /// tests can call this to drive a specific number of idle ticks.
    func sweepPlaceholderFrames(maxFiles: Int = 8) {
        guard maxFiles > 0, loadIndex() else { return }
        placeholderSweepHasMore = sweepPlaceholderBatch(maxFiles: maxFiles)
        if placeholderSweepHasMore { Task { await schedulePlaceholderSweep() } }
    }

    @discardableResult
    private func sweepPlaceholderBatch(maxFiles: Int) -> Bool {
        if placeholderSweepKeys.isEmpty {
            placeholderSweepKeys = entries.keys.sorted()
            placeholderSweepCursor = 0
        }
        let start = min(placeholderSweepCursor, placeholderSweepKeys.count)
        let batch = Array(placeholderSweepKeys.dropFirst(start).prefix(maxFiles))
        placeholderSweepFilesExamined += batch.count
        placeholderSweepLargestBatch = max(placeholderSweepLargestBatch, batch.count)
        for hash in batch {
            let url = fileURL(forHash: hash)
            let fileIdentity = Self.fileIdentity(at: url)
            guard let frame = try? PresentationFrameEnvelope.read(
                from: url, expectedAssetID: nil, includeRaster: false
            ), Self.hasPlaceholderIdentity(frame) else { continue }
            removeIfSameFile(
                url, hash: hash, metadata: frame.metadata, fileIdentity: fileIdentity
            )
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

    // MARK: Invalidation and pinning

    /// Remove every frame belonging to these assets (deletion, source replacement).
    func invalidate(identities: Set<PortablePhotoIdentity>) {
        guard loadIndex() else { return }
        for identity in identities {
            guard let hash = Self.assetHash(identity.assetID) else { continue }
            cancelPendingWrite(forHash: hash)
            remove(hash: hash)
        }
    }

    /// Assets whose frames eviction must not remove — the active photo and the visible window.
    func setPinned(_ assetIDs: Set<PortablePhotoAssetID>) {
        pinned = Set(assetIDs.compactMap(Self.assetHash))
    }

    // MARK: Internals

    nonisolated static func assetHash(_ assetID: PortablePhotoAssetID) -> String? {
        SHA256.hash(data: Data(assetID.raw.utf8)).hexString
    }

    private func fileURL(forHash hash: String) -> URL {
        directory.appendingPathComponent("\(hash).\(PresentationFrameEnvelope.fileExtension)")
    }

    private func cancelPendingWrite(forHash hash: String) {
        guard let pending = pendingWrites.removeValue(forKey: hash) else { return }
        pending.task.cancel()
        pending.deadlineTask.cancel()
    }

    private func writePendingWrite(hash: String, token: UInt64) {
        guard let pending = pendingWrites[hash], pending.token == token else { return }
        write(pending.frame, envelope: pending.envelope, hash: hash, token: token)
        guard pendingWrites[hash]?.token == token else { return }
        pendingWrites.removeValue(forKey: hash)?.deadlineTask.cancel()
    }

    /// Bytes the queued writes will occupy, excluding one frame that is being replaced. Each
    /// envelope is encoded at most once while it waits, and the write reuses it.
    private func pendingWriteBytes(excluding excludedHash: String? = nil) -> Int64 {
        var total: Int64 = 0
        for hash in pendingWrites.keys where hash != excludedHash {
            total += Int64(
                pendingEnvelope(forHash: hash)?.count
                    ?? pendingWrites[hash]?.frame.rasterData.count ?? 0
            )
        }
        return total
    }

    /// The queued frame's envelope, encoded on first use and kept on the pending write.
    private func pendingEnvelope(forHash hash: String) -> Data? {
        guard let pending = pendingWrites[hash] else { return nil }
        if let envelope = pending.envelope { return envelope }
        guard let envelope = try? PresentationFrameEnvelope.encode(pending.frame)
        else { return nil }
        pendingWrites[hash]?.envelope = envelope
        return envelope
    }

    private func writeLatestPendingWrite(hash: String, deadlineID: UInt64) {
        guard let pending = pendingWrites[hash], pending.deadlineID == deadlineID else { return }
        writePendingWrite(hash: hash, token: pending.token)
    }

    /// `envelope` is the frame's encoding when a caller already produced it; otherwise it is
    /// encoded here, after the cancellation and supersession checks, so a superseded write costs
    /// nothing.
    private func write(
        _ frame: PresentationFrame, envelope: Data?, hash: String, token: UInt64
    ) {
        guard !Self.hasPlaceholderIdentity(frame) else {
            placeholderWritesSkipped += 1
            KromoraObservability.event(.frameWriteSkippedPlaceholder)
            return
        }
        guard !Task.isCancelled, pendingWrites[hash]?.token == token else { return }
        guard loadIndex() else {
            let reason = lastIndexLoadError.map { PreviewCacheWriteFailureReason($0) } ?? .other
            recordWriteFailure(reason: reason, retry: .notAttempted)
            return
        }
        let data: Data
        do {
            data = try envelope ?? PresentationFrameEnvelope.encode(frame)
        } catch {
            recordWriteFailure(reason: .encodingFailed, retry: .notAttempted)
            return
        }
        let url = fileURL(forHash: hash)
        // The store is an optimization and never a render prerequisite: a lost write is recorded
        // and dropped, and the next render simply misses.
        guard publish(data, to: url) else { return }
        let now = Date()
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: url.path)
        if let old = entries.updateValue(
            Entry(size: Int64(data.count), lastAccess: now, persistedAccess: now), forKey: hash
        ) { totalBytes -= old.size }
        totalBytes += Int64(data.count)
        enforceCap(protecting: hash)
    }

    /// Publishes a complete envelope, retrying once. A transient failure recovers on the retry. A
    /// persistent one, such as a full or read-only volume, fails again and the write is dropped.
    /// Both outcomes are recorded, so a lost write is never silent.
    private func publish(_ data: Data, to url: URL) -> Bool {
        do {
            try writeAtomically(data, to: url)
            return true
        } catch let firstError {
            do {
                try writeAtomically(data, to: url)
                recordWriteFailure(
                    reason: PreviewCacheWriteFailureReason(firstError), retry: .recovered
                )
                return true
            } catch let retryError {
                recordWriteFailure(reason: PreviewCacheWriteFailureReason(retryError), retry: .lost)
                return false
            }
        }
    }

    private func recordWriteFailure(
        reason: PreviewCacheWriteFailureReason, retry: PreviewCacheWriteDiagnostics.RetryOutcome
    ) {
        let report = writeDiagnostics.record(
            reason: reason, retry: retry, at: ContinuousClock.now,
            reportInterval: Self.writeFailureReportInterval
        )
        if let report { KromoraObservability.frameWriteFailure(detail: report) }
    }

    /// Stage a complete envelope beside its destination, then use the filesystem's atomic rename
    /// to publish it. A process interruption while staging leaves the old entry untouched; an
    /// interruption during rename exposes either the prior complete envelope or the new one.
    private func writeAtomically(_ data: Data, to destination: URL) throws {
        let staging = directory.appendingPathComponent(
            ".\(destination.lastPathComponent).\(UUID().uuidString).partial"
        )
        defer { try? FileManager.default.removeItem(at: staging) }

        try data.write(to: staging)
        try beforeAtomicReplace?(staging, destination)
        let result = staging.withUnsafeFileSystemRepresentation { source -> Int32? in
            guard let source else { return nil }
            return destination.withUnsafeFileSystemRepresentation { target -> Int32? in
                guard let target else { return nil }
                return Darwin.rename(source, target)
            }
        }
        guard let result else { throw POSIXError(.EINVAL) }
        guard result == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Recency moves in memory on every hit. The file is touched only when its persisted date has
    /// fallen `recencyPersistInterval` behind, so repeated hits on one frame cost no metadata
    /// writes.
    private func touch(_ hash: String) {
        guard var entry = entries[hash] else { return }
        let now = Date()
        entry.lastAccess = now
        if now.timeIntervalSince(entry.persistedAccess) >= Self.recencyPersistInterval {
            entry.persistedAccess = now
            try? FileManager.default.setAttributes(
                [.modificationDate: now], ofItemAtPath: fileURL(forHash: hash).path
            )
        }
        entries[hash] = entry
    }

    private func remove(hash: String) {
        guard let entry = entries.removeValue(forKey: hash) else { return }
        try? FileManager.default.removeItem(at: fileURL(forHash: hash))
        totalBytes -= entry.size
    }

    private func removeIfSameFile(
        _ url: URL, hash: String, metadata: PresentationFrameMetadata,
        fileIdentity: String?
    ) {
        guard let fileIdentity, Self.fileIdentity(at: url) == fileIdentity,
              entries[hash] != nil,
              let current = try? PresentationFrameEnvelope.read(
                from: url, expectedAssetID: nil, includeRaster: false
              ), current.metadata == metadata else { return }
        remove(hash: hash)
    }

    private static func fileIdentity(at url: URL) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let device = attributes[.systemNumber], let inode = attributes[.systemFileNumber]
        else { return nil }
        return "\(device):\(inode)"
    }

    private static func hasPlaceholderIdentity(_ frame: PresentationFrame) -> Bool {
        frame.identity.sourceFingerprint.isBrowsingPlaceholder
            || frame.signature.source.sourceFingerprint.isBrowsingPlaceholder
    }

    private static func hasPlaceholderIdentity(_ frame: PresentationFrameMetadata) -> Bool {
        frame.identity.sourceFingerprint.isBrowsingPlaceholder
            || frame.signature.source.sourceFingerprint.isBrowsingPlaceholder
    }

    /// Corruption removes exactly this entry. An unsupported container version or an unreadable
    /// file is left alone: the former is replaced by the next write, the latter may be transient.
    private func discardIfDamaged(_ error: PresentationFrameEnvelope.DecodeError, hash: String) {
        switch error {
        case .unsupportedVersion, .unreadable: return
        default: remove(hash: hash)
        }
    }

    private func discardIfDamaged(_ error: any Error, hash: String) {
        if let error = error as? PresentationFrameEnvelope.DecodeError {
            discardIfDamaged(error, hash: hash)
        }
    }

    private func enforceCap(protecting justWritten: String? = nil) {
        guard totalBytes > capBytes else { return }
        let candidates = entries
            .filter { $0.key != justWritten && !pinned.contains($0.key) }
            .sorted { $0.value.lastAccess < $1.value.lastAccess }
        for (hash, _) in candidates {
            guard totalBytes > capBytes else { break }
            remove(hash: hash)
        }
    }

    @discardableResult
    private func loadIndex() -> Bool {
        if didLoadIndex {
            Task { [weak self] in await self?.schedulePlaceholderSweep() }
            return true
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let files = try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            )
            var legacy: [URL] = []
            for url in files {
                let name = url.lastPathComponent
                if url.pathExtension == PresentationFrameEnvelope.fileExtension {
                    guard let values = try? url.resourceValues(
                        forKeys: [.fileSizeKey, .contentModificationDateKey]
                    ), let size = values.fileSize.map(Int64.init) else { continue }
                    let hash = url.deletingPathExtension().lastPathComponent
                    let modified = values.contentModificationDate ?? .distantPast
                    entries[hash] = Entry(
                        size: size, lastAccess: modified, persistedAccess: modified
                    )
                    totalBytes += size
                } else if name == "version"
                    || (name.hasPrefix("preview-") && url.pathExtension.lowercased() == "jpg") {
                    legacy.append(url)
                }
            }
            didLoadIndex = true
            lastIndexLoadError = nil
            enforceCap()
            scheduleLegacyCleanup(legacy)
            Task { [weak self] in await self?.schedulePlaceholderSweep() }
            return true
        } catch {
            lastIndexLoadError = error
            return false
        }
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
        placeholderSweepHasMore = sweepPlaceholderBatch(maxFiles: 8)
    }

    private func placeholderSweepFinished(outcome: ImageWorkScheduler.TerminalOutcome) async {
        placeholderSweepScheduled = false
        if outcome == .completed, placeholderSweepHasMore { await schedulePlaceholderSweep() }
    }

    /// Exact-key JPEGs from the previous cache are never read. They are deleted a few at a time,
    /// yielding to higher-priority scheduler work between batches.
    private func scheduleLegacyCleanup(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        legacyCleanupTask = Task {
            var remaining = urls[...]
            while !remaining.isEmpty, !Task.isCancelled {
                for url in remaining.prefix(16) { try? FileManager.default.removeItem(at: url) }
                remaining = remaining.dropFirst(16)
                await Task.yield()
            }
        }
    }
}

/// Why a disposable cache write did not reach the filesystem. The vocabulary is fixed so a report
/// stays bounded, and it never carries a path or a localized message.
enum PreviewCacheWriteFailureReason: String, Sendable {
    case noSpace
    case quotaExceeded
    case readOnly
    case permissionDenied
    case ioError
    case encodingFailed
    case other

    init(_ error: any Error) {
        switch Self.posixCode(of: error) {
        case .ENOSPC?: self = .noSpace
        case .EDQUOT?: self = .quotaExceeded
        case .EROFS?: self = .readOnly
        case .EACCES?, .EPERM?: self = .permissionDenied
        case .EIO?: self = .ioError
        default: self = .other
        }
    }

    /// A failed write carries its POSIX cause either directly or under `NSUnderlyingErrorKey`.
    private static func posixCode(of error: any Error) -> POSIXErrorCode? {
        if let posix = error as? POSIXError { return posix.code }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain {
            return POSIXErrorCode(rawValue: Int32(truncatingIfNeeded: nsError.code))
        }
        guard let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? any Error else {
            return nil
        }
        return posixCode(of: underlying)
    }
}

/// Cumulative record of disposable-cache writes that did not publish. Counts never reset and the
/// reasons are a fixed set, so the record stays bounded for the life of the process. Counting and
/// reporting are separate: every failure is counted, but a report is produced only once the
/// interval has elapsed since the last one.
struct PreviewCacheWriteDiagnostics: Sendable {
    enum RetryOutcome: String, Sendable {
        /// The first attempt failed and the single retry published the frame.
        case recovered
        /// The retry failed too, so the frame was dropped.
        case lost
        /// No write was attempted: the directory could not be loaded or the envelope could not be
        /// encoded, so there was nothing to retry.
        case notAttempted
    }

    /// Writes that failed at least once, whether or not the retry recovered them.
    private(set) var failedWrites = 0
    /// Writes that never reached disk. The next render has to produce each of these frames again.
    private(set) var lostWrites = 0
    private(set) var reasonCounts: [PreviewCacheWriteFailureReason: Int] = [:]
    private var lastReportInstant: ContinuousClock.Instant?
    private var failedWritesAtLastReport = 0

    init() {}

    init(failedWrites: Int, lostWrites: Int, reasonCounts: [PreviewCacheWriteFailureReason: Int]) {
        self.failedWrites = failedWrites
        self.lostWrites = lostWrites
        self.reasonCounts = reasonCounts
    }

    /// Counts one failed write. Returns the report to log when this failure is due one, or nil
    /// while the interval since the last report has not elapsed.
    mutating func record(
        reason: PreviewCacheWriteFailureReason, retry: RetryOutcome,
        at now: ContinuousClock.Instant, reportInterval: Duration
    ) -> String? {
        failedWrites = incrementSaturated(failedWrites)
        if retry != .recovered { lostWrites = incrementSaturated(lostWrites) }
        reasonCounts[reason] = incrementSaturated(reasonCounts[reason, default: 0])
        if let lastReportInstant, lastReportInstant.duration(to: now) < reportInterval {
            return nil
        }
        let suppressed = failedWrites > failedWritesAtLastReport
            ? failedWrites - failedWritesAtLastReport - 1 : 0
        lastReportInstant = now
        failedWritesAtLastReport = failedWrites
        let reasons = reasonCounts
            .sorted { $0.key.rawValue < $1.key.rawValue }
            .map { "\($0.key.rawValue):\($0.value)" }
            .joined(separator: ",")
        return "failedWrites=\(failedWrites) lostWrites=\(lostWrites) reasons={\(reasons)} "
            + "reason=\(reason.rawValue) retry=\(retry.rawValue) suppressed=\(suppressed)"
    }

    private func incrementSaturated(_ value: Int) -> Int {
        value == .max ? .max : value + 1
    }
}
