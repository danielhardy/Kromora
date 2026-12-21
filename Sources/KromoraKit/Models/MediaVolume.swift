import Foundation

/// A mounted, removable volume that contains at least one file Kromora can open, or whose contents
/// need a user grant before Kromora can inspect them.
///
/// This is deliberately a value rather than a `URL` list owned by the view.  It is the seam used
/// by tests to describe fixture volumes and keeps hardware discovery out of the selector UI.
struct MediaVolume: Identifiable, Codable, Hashable, Sendable {
    let id: String
    let name: String
    let url: URL
    let bookmarkData: Data?
    /// True when discovery found the volume but the sandbox could not inspect its contents yet.
    /// Such a volume remains available for the Open-panel recovery flow and is labeled accordingly.
    let requiresAccessGrant: Bool

    init(
        id: String? = nil,
        name: String,
        url: URL,
        bookmarkData: Data? = nil,
        requiresAccessGrant: Bool = false
    ) {
        let canonical = url.standardizedFileURL.resolvingSymlinksInPath()
        self.id = id ?? canonical.path
        self.name = name
        self.url = canonical
        self.bookmarkData = bookmarkData
        self.requiresAccessGrant = requiresAccessGrant
    }

    var menuLabel: String {
        requiresAccessGrant ? "\(name) — Access needed" : name
    }

    var accessHint: String? {
        requiresAccessGrant ? "Access needed — open to check for photos." : nil
    }

    /// Resolve a bookmark granted by an Open panel before touching the volume. Discovery can
    /// produce a raw mount URL, while a sandbox fallback produces a security-scoped URL.
    func resolvedAccessURL() -> URL {
        guard let bookmarkData else { return url }
        var isStale = false
        return (try? SecurityScopedBookmark.resolve(bookmarkData, isStale: &isStale)) ?? url
    }
}

/// One image admitted by a removable-volume scan.  The selector gets display-ready metadata here,
/// while the collection later builds the normal `PhotoAsset` record from the same URL.
struct MediaVolumeFile: Identifiable, Sendable, Equatable {
    let id: String
    let url: URL
    let filename: String
    let orientation: Int
    let metadata: ImageMetadata
    /// EXIF capture time, falling back to the file's creation date; nil only when neither is known.
    let captureDate: Date?

    init(url: URL, filename: String? = nil, orientation: Int = 1,
         metadata: ImageMetadata = ImageMetadata(), captureDate: Date? = nil) {
        self.url = url.standardizedFileURL
        self.id = self.url.path
        self.filename = filename ?? url.lastPathComponent
        self.orientation = orientation
        self.metadata = metadata
        self.captureDate = captureDate
    }

    /// Display order for a scanned volume: capture time ascending, undated files last, ties broken
    /// by path. Shared by the final scan result and the streaming merge, so a list built from
    /// batches is identical to the fully scanned one.
    static func displayOrder(_ lhs: MediaVolumeFile, _ rhs: MediaVolumeFile) -> Bool {
        switch (lhs.captureDate, rhs.captureDate) {
        case let (a?, b?) where a != b: return a < b
        case (nil, _?): return false
        case (_?, nil): return true
        default: return lhs.url.path.localizedStandardCompare(rhs.url.path) == .orderedAscending
        }
    }

    /// Folds a streamed batch into an already ordered list, keeping display order and skipping
    /// files the list already holds.
    static func merging(_ ordered: [MediaVolumeFile], _ batch: [MediaVolumeFile]) -> [MediaVolumeFile] {
        let known = Set(ordered.map(\.id))
        var seen = known
        let fresh = batch.filter { seen.insert($0.id).inserted }
        guard !fresh.isEmpty else { return ordered }
        return (ordered + fresh).sorted(by: displayOrder)
    }

    var orientationLabel: String {
        switch orientation {
        case 3: return "180°"
        case 6: return "90°"
        case 8: return "270°"
        case 5, 7: return "Rotated"
        default: return ""
        }
    }

    var metadataSummary: String? {
        let camera = [metadata.make, metadata.model].compactMap { $0 }.joined(separator: " ")
        let dimensions: String? = if let width = metadata.pixelWidth, let height = metadata.pixelHeight {
            "\(width) × \(height)"
        } else {
            nil
        }
        let values = [camera.nilIfEmpty, dimensions, metadata.lens].compactMap { $0 }
        return values.isEmpty ? nil : values.joined(separator: "  ·  ")
    }
}

/// Files taken on one calendar day, in display order. `day` is nil for files with no known date.
struct MediaVolumeDayGroup: Identifiable, Equatable {
    let day: Date?
    let files: [MediaVolumeFile]
    var id: Date { day ?? .distantPast }

    /// Groups already-sorted files by calendar day, preserving their order.
    static func groups(for files: [MediaVolumeFile], calendar: Calendar = .current) -> [MediaVolumeDayGroup] {
        var result: [MediaVolumeDayGroup] = []
        for file in files {
            let day = file.captureDate.map { calendar.startOfDay(for: $0) }
            if let last = result.last, last.day == day {
                result[result.count - 1] = MediaVolumeDayGroup(day: day, files: last.files + [file])
            } else {
                result.append(MediaVolumeDayGroup(day: day, files: [file]))
            }
        }
        return result
    }
}

struct MediaVolumeScanResult: Sendable, Equatable {
    let files: [MediaVolumeFile]
    let warnings: [String]
}

/// Files and warnings found since the previous batch, in discovery order. A scan is finished when
/// its stream ends; folding every batch with `MediaVolumeFile.merging` yields the scan result.
struct MediaVolumeScanBatch: Sendable, Equatable {
    let files: [MediaVolumeFile]
    let warnings: [String]
}

/// Selection state for the image-first volume sheet. Keeping this independent of SwiftUI makes
/// select-all/none, toggle, and cancellation behavior deterministic in tests.
struct MediaVolumeSelectionModel: Sendable, Equatable {
    private(set) var selectedIDs: Set<String> = []
    /// The last plain click; a shift-click selects everything between it and the clicked file.
    private(set) var anchorID: String?

    /// Files the user clicked or range-selected. Default selection (arrivals, Select All, and
    /// late "already in library" tags) never overrides these.
    private(set) var explicitIDs: Set<String> = []

    var count: Int { selectedIDs.count }

    /// Selects every file except `excluded` (files already in the library), as a fresh default.
    mutating func selectAll(in files: [MediaVolumeFile], excluding excluded: Set<String> = []) {
        selectAll(ids: files.map(\.id), excluding: excluded)
    }

    mutating func selectAll(ids: [String], excluding excluded: Set<String> = []) {
        selectedIDs = Set(ids).subtracting(excluded)
        explicitIDs.removeAll()
    }

    mutating func clear() {
        selectedIDs.removeAll()
        explicitIDs.removeAll()
        anchorID = nil
    }

    /// Adds files without touching the rest of the selection or the shift-click anchor, so a
    /// streamed batch never disturbs choices already made.
    mutating func select(_ files: [MediaVolumeFile], excluding excluded: Set<String> = []) {
        select(ids: files.map(\.id), excluding: excluded)
    }

    mutating func select(ids: [String], excluding excluded: Set<String> = []) {
        selectedIDs.formUnion(ids.filter { !excluded.contains($0) })
    }

    /// Drops files that were only selected by default and have since been identified as already
    /// in the library. A file the user chose themselves keeps its state.
    mutating func deselectDefaults(_ ids: Set<String>) {
        selectedIDs.subtract(ids.subtracting(explicitIDs))
    }

    mutating func toggle(_ file: MediaVolumeFile) {
        toggle(id: file.id)
    }

    mutating func toggle(id: String) {
        if !selectedIDs.insert(id).inserted {
            selectedIDs.remove(id)
        }
        explicitIDs.insert(id)
        anchorID = id
    }

    mutating func selectRange(to file: MediaVolumeFile, in files: [MediaVolumeFile]) {
        selectRange(toID: file.id, in: files.map(\.id))
    }

    mutating func selectRange(toID id: String, in ids: [String]) {
        guard let anchorID,
              let from = ids.firstIndex(of: anchorID),
              let to = ids.firstIndex(of: id) else {
            toggle(id: id)
            return
        }
        for item in ids[min(from, to)...max(from, to)] {
            selectedIDs.insert(item)
            explicitIDs.insert(item)
        }
    }

    func contains(_ file: MediaVolumeFile) -> Bool {
        selectedIDs.contains(file.id)
    }

    func contains(id: String) -> Bool {
        selectedIDs.contains(id)
    }
}

enum MediaVolumeError: LocalizedError, Sendable, Equatable {
    case permissionDenied(String)
    case volumeRemoved(String)
    case unreadable(String)

    var errorDescription: String? {
        switch self {
        case .permissionDenied(let name): return "Permission denied for \(name)."
        case .volumeRemoved(let name): return "\(name) is no longer available."
        case .unreadable(let name): return "Can't read \(name)."
        }
    }
}

/// Progress of a removable-volume import, published to the Library status surface.
struct MediaVolumeImportProgress: Equatable, Sendable {
    let total: Int
    var processed: Int
    var imported: Int
    var duplicates: Int = 0
    var skipped: Int
    var failed: Int = 0
    var failureReasons: [String] = []
    var currentName: String?
    var cancelled: Bool

    var fraction: Double {
        guard total > 0 else { return 1 }
        return min(1, Double(processed) / Double(total))
    }
}

/// Discovery and scanning are injected so removable-media behavior can be exercised with fixture
/// volumes and failure-injecting fakes. The production implementation never writes to a volume.
protocol MediaVolumeProviding: Sendable {
    /// Whether a permission failure can be recovered by asking the user to select the volume in
    /// an Open panel. Fixture providers leave this false so tests never present AppKit UI.
    var supportsInteractiveAccessGrant: Bool { get }
    func discover() async -> [MediaVolume]
    func scan(_ volume: MediaVolume) async throws -> MediaVolumeScanResult
    func scan(
        _ volume: MediaVolume,
        access: SecurityScopedResourceAccess?
    ) async throws -> MediaVolumeScanResult
    /// Streams the scan as batches so the selector can show images while the card is still being
    /// read. The stream ends when the scan is complete and throws the scan's error.
    func scanBatches(
        _ volume: MediaVolume,
        access: SecurityScopedResourceAccess?
    ) -> AsyncThrowingStream<MediaVolumeScanBatch, Error>
}

extension MediaVolumeProviding {
    var supportsInteractiveAccessGrant: Bool { false }

    /// Providers without incremental discovery deliver their whole result as one batch.
    func scanBatches(
        _ volume: MediaVolume,
        access: SecurityScopedResourceAccess?
    ) -> AsyncThrowingStream<MediaVolumeScanBatch, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let result = try await scan(volume, access: access)
                    continuation.yield(MediaVolumeScanBatch(files: result.files, warnings: result.warnings))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func scan(
        _ volume: MediaVolume,
        access: SecurityScopedResourceAccess?
    ) async throws -> MediaVolumeScanResult {
        try await scan(volume)
    }
}

private extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
