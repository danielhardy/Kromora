import Foundation
import Observation
import os

/// Manages discovered and explicitly imported LUT files, scanning and grouping by subfolder.
@MainActor
@Observable
final class LUTLibrary {
    private nonisolated static let log = Logger(subsystem: "com.kromora.app", category: "lut-library")

    private struct ImportedAccess {
        let url: URL
        let access: SecurityScopedResourceAccess
    }


    enum LookCollectionID: String, CaseIterable, Identifiable, Sendable {
        case starter
        case my

        var id: Self { self }

        var title: String {
            switch self {
            case .starter: return "Starter Looks"
            case .my: return "My Looks"
            }
        }

        var isReadOnly: Bool { self == .starter }
    }

    struct LookCollection: Identifiable, Sendable {
        let id: LookCollectionID
        let looks: [CubeLUT]

        var title: String { id.title }
        var isReadOnly: Bool { id.isReadOnly }
    }

    struct Category: Identifiable, Sendable {
        let id: String      // category name
        let name: String
        let luts: [CubeLUT]
        let source: LUTSource

        init(id: String, name: String, luts: [CubeLUT], source: LUTSource = .user) {
            self.id = id
            self.name = name
            self.luts = luts
            self.source = source
        }
    }

    /// Bundled category order is explicit rather than alphabetical. A category outside the list
    /// sorts alphabetically after Cine and before Monochrome, so Monochrome always stays last.
    nonisolated static let starterCategoryOrder = ["Slide", "Negative", "Cine", "Monochrome"]

    nonisolated static func starterCategoryPrecedes(_ left: String, _ right: String) -> Bool {
        let unknownRank = Double(starterCategoryOrder.count) - 1.5
        func rank(_ name: String) -> Double {
            // Unknown categories share the slot between Cine and the final (Monochrome) entry.
            starterCategoryOrder.firstIndex(of: name).map(Double.init) ?? unknownRank
        }
        let leftRank = rank(left), rightRank = rank(right)
        if leftRank != rightRank { return leftRank < rightRank }
        return left.localizedStandardCompare(right) == .orderedAscending
    }

    var categories: [Category] = []
    var allLUTs: [CubeLUT] = []
    var folderURL: URL?
    var scanError: String?
    /// True while a folder scan is running. Drives the sidebar's progress hint.
    var isScanning: Bool = false
    /// True while one or more explicitly imported files are being parsed.
    var isImporting: Bool = false

    /// Import failures are kept separate from folder-scan failures so one malformed external file
    /// does not blank a healthy Look folder.
    var importError: String?

    /// The two product-facing collections are projections of the canonical category browser.
    /// Keeping the folder categories underneath preserves folder scans and older integrations,
    /// while the inspector gets one stable collection for each provenance boundary.
    ///
    /// Starter Looks deliberately retain category ordering so the picker can present each
    /// category as a contiguous group. The order is Slide, Negative, Cine, then Monochrome last.
    ///
    /// Memoized against `libraryRevision` (KRMA-521): filtering/sorting runs only when the
    /// canonical categories change, not on every access during grid/inspector reevaluation.
    var starterCategories: [Category] {
        if let cached = cachedStarterCategories, cached.revision == libraryRevision {
            return cached.value
        }
        let value = categories
            .filter { $0.source == .bundled }
            .sorted { Self.starterCategoryPrecedes($0.name, $1.name) }
        cachedStarterCategories = (libraryRevision, value)
        projectionRebuildCount &+= 1
        return value
    }

    var starterLooks: [CubeLUT] {
        if let cached = cachedStarterLooks, cached.revision == libraryRevision {
            return cached.value
        }
        let value = starterCategories.flatMap(\.luts)
        cachedStarterLooks = (libraryRevision, value)
        return value
    }
    var myLooks: [CubeLUT] {
        if let cached = cachedMyLooks, cached.revision == libraryRevision {
            return cached.value
        }
        let value = sortedLooks(excluding: .bundled)
        cachedMyLooks = (libraryRevision, value)
        return value
    }
    /// Every Look in the order the browser shows them: My Looks alphabetically, then the Starter
    /// categories. Keyboard auditioning walks this order so Down always moves to the row below.
    var browserOrderedLooks: [CubeLUT] { myLooks + starterLooks }

    var lookCollections: [LookCollection] {
        if let cached = cachedLookCollections, cached.revision == libraryRevision {
            return cached.value
        }
        let value = LookCollectionID.allCases.map { id in
            LookCollection(id: id, looks: id == .starter ? starterLooks : myLooks)
        }
        cachedLookCollections = (libraryRevision, value)
        return value
    }

    /// Revision bumped by every `publishCategories()` so memoized projections invalidate exactly
    /// once per library change. Tests assert `projectionRebuildCount` stays stable across
    /// repeated reads without an intervening publish.
    private(set) var libraryRevision: UInt64 = 0
    /// Number of times the starter-category projection was rebuilt. Test-only diagnostics;
    /// production code must read the memoized accessors, not this counter.
    @ObservationIgnored private(set) var projectionRebuildCount = 0
    @ObservationIgnored private var cachedStarterCategories: (revision: UInt64, value: [Category])?
    @ObservationIgnored private var cachedStarterLooks: (revision: UInt64, value: [CubeLUT])?
    @ObservationIgnored private var cachedMyLooks: (revision: UInt64, value: [CubeLUT])?
    @ObservationIgnored private var cachedLookCollections: (revision: UInt64, value: [LookCollection])?

    /// Content hashes of every Look the browser holds, refreshed by each publish. A value snapshot
    /// rather than a live query, so an owner can diff two of them without racing a scan.
    private(set) var snapshot: LookLibrarySnapshot = .empty

    /// Fired after every scan or import publishes its results, whatever started it, with what that
    /// publish changed relative to the previous one.
    ///
    /// A `LUTID` is a file path, so a `.cube` replaced in place keeps its identity. The delta says
    /// which IDs now resolve to different bytes (or to none), so the owner can re-render exactly the
    /// work that referenced them. A byte-identical rescan arrives as `isEmpty`, and the owner is
    /// expected to do no image work for it.
    ///
    /// A closure rather than a call at each scan site because it covers *every* scan — `setFolder`,
    /// `restoreFolder`, and the rescan after a save — instead of relying on the next person to
    /// remember. The library stays ignorant of the renderer, which is why this is a closure the owner
    /// wires rather than an engine reference held here.
    @ObservationIgnored var onScanned: ((LookLibraryDelta) -> Void)?
    /// Fired after a valid external file has joined the canonical Look browser.
    @ObservationIgnored var onImported: ((CubeLUT) -> Void)?
    /// Fired when an explicit import cannot be read or parsed.
    @ObservationIgnored var onImportError: ((String) -> Void)?

    /// Non-fatal diagnostics from the bundled starter resource loader. A damaged starter entry is
    /// omitted, but these diagnostics never replace a healthy user library.
    private(set) var bundledLoadWarnings: [String]

    /// The acknowledgement text shown in the Look inspector and sourced from the bundled manifest.
    let bundledAcknowledgement: String

    private static let settingsKey = "lutFolderBookmark"
    private static let importedBookmarksKey = "kromora.importedLUTBookmarks"
    /// A plain path is only a fallback for environments that cannot create or resolve a security
    /// scoped bookmark (notably headless/test filesystems). The bookmark remains authoritative
    /// whenever it is available, while the path keeps an imported Look durable before relaunch.
    private static let importedPathsKey = "kromora.importedLUTPaths"
    private static let legacyImportedBookmarksKey = "lumo.importedLUTBookmarks"
    private static let hiddenLookIDsKey = "kromora.hiddenLookIDs"

    /// Folder whose security scope we hold open, so it can be released when we
    /// move to a different folder or the library goes away.
    @ObservationIgnored private var scopedAccess: SecurityScopedResourceAccess?
    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var importTask: Task<Void, Never>?
    @ObservationIgnored private var scannedCategories: [Category] = []
    @ObservationIgnored private let bundledCategories: [Category]
    @ObservationIgnored private var importedSourceURLs: [URL] = []
    @ObservationIgnored private var importedLUTs: [CubeLUT] = []
    @ObservationIgnored private var importedAccesses: [ImportedAccess] = []
    @ObservationIgnored private var hiddenLookIDs: Set<String> = []

    /// The app-owned home for user-created/imported Looks. A user-selected folder may still be
    /// browsed through `setFolder`, but saved Looks have one stable destination supplied here.
    let userLookFolderURL: URL
    /// Explicit product-facing spelling for callers that need the canonical storage location.
    var canonicalUserLookFolderURL: URL { userLookFolderURL }
    @ObservationIgnored private let preferences: UserDefaults

    init(
        preferences: UserDefaults = .standard,
        userLookFolderURL: URL? = nil,
        includeBundled: Bool = false
    ) {
        self.preferences = preferences
        self.userLookFolderURL = userLookFolderURL ?? KromoraSettings.defaultUserLookFolderURL()
        let bundled = includeBundled ? BundledLookLibrary.load() : nil
        self.bundledCategories = bundled?.categories ?? []
        self.bundledLoadWarnings = bundled?.warnings ?? []
        self.bundledAcknowledgement = bundled?.manifest.acknowledgement ?? ""
        self.hiddenLookIDs = Set(preferences.stringArray(forKey: Self.hiddenLookIDsKey) ?? [])
        migrateLegacyPreferences()
        restoreImportedLUTs()
        publishCategories()
    }

    deinit {
        scopedAccess?.release()
        for item in importedAccesses { item.access.release() }
    }

    /// Cancel folder and imported-file parsing and wait for their detached readers to finish.
    /// This is used by the test lifecycle before a temporary Look folder is removed.
    func shutdown() async {
        let scan = scanTask
        let importing = importTask
        scanTask?.cancel()
        importTask?.cancel()
        if let scan { await scan.value }
        if let importing { await importing.value }
        scanTask = nil
        importTask = nil
        isScanning = false
        isImporting = false
        scopedAccess?.release()
        scopedAccess = nil
        for item in importedAccesses { item.access.release() }
        importedAccesses.removeAll()
    }

    // MARK: - Folder management

    private func migrateLegacyPreferences() {
        guard preferences.object(forKey: Self.importedBookmarksKey) == nil,
              let value = preferences.object(forKey: Self.legacyImportedBookmarksKey) else { return }
        preferences.set(value, forKey: Self.importedBookmarksKey)
    }

    /// Security scopes backing the current Looks, for workers that must keep them open across a read.
    var retainedAccesses: [SecurityScopedResourceAccess] {
        (scopedAccess.map { [$0] } ?? []) + importedAccesses.map(\.access)
    }

    func setFolder(_ url: URL, access: SecurityScopedResourceAccess? = nil) {
        saveBookmark(for: url)
        self.folderURL = url
        if let access {
            scopedAccess = access
        } else if scopedAccess?.url != url {
            scopedAccess = SecurityScopedResourceAccess.startAccessing(url)
        }
        scan(url)
    }

    func restoreFolder() {
        guard let data = preferences.data(forKey: Self.settingsKey) else { return }
        var isStale = false
        guard let url = try? SecurityScopedBookmark.resolve(data, isStale: &isStale) else { return }

        guard let access = SecurityScopedResourceAccess.startAccessing(url) else { return }
        scopedAccess = access

        // A stale bookmark still resolves once, but won't next launch unless we
        // mint a fresh one now that we hold access.
        if isStale { saveBookmark(for: url) }

        self.folderURL = url
        scan(url)
    }

    private func saveBookmark(for url: URL) {
        do {
            let bookmark = try SecurityScopedBookmark.create(for: url)
            preferences.set(bookmark, forKey: Self.settingsKey)
        } catch {
            Self.log.error("Failed to save LUT folder bookmark: \(error, privacy: .private)")
        }
    }

    // MARK: - Scanning

    /// Scan `folder` for supported LUT files **off the main actor**, then publish the
    /// finished categories. A 33³ LUT is ~36k lines of text to parse, so a
    /// folder of a few dozen looks would otherwise stall the window at launch.
    func scan(_ folder: URL) {
        scanTask?.cancel()
        scanError = nil
        isScanning = true
        let access = scopedAccess

        scanTask = Task { [weak self, access] in
            var interval = KromoraSignpostInterval(
                .scan,
                context: KromoraTraceContext(sourceFingerprint: folder.standardizedFileURL.path, quality: "background")
            )
            defer { interval.end() }
            let outcome = await Self.scanOffActor(folder, access: access)
            guard !Task.isCancelled else { return }

            guard let self else { return }
            self.isScanning = false
            switch outcome {
            case .failure(let message):
                self.scanError = message
                self.scannedCategories = []
            case .success(let cats):
                self.scanError = nil
                self.scannedCategories = cats
            }
            // On the failure path too: a scan that found nothing still means the folder changed, and
            // every Look it used to hold is now in `disappeared`.
            let delta = self.publishCategories()
            self.onScanned?(delta)
        }
    }

    // MARK: - External file import

    /// Add a `.cube` or text-based `.look` from any user-selected file location to the canonical
    /// Look browser. The original path is retained, rather than copying the table into an app-owned
    /// file, so a persisted `LUTID` continues to identify the same resource and an explicit refresh
    /// can observe a file replacement.
    func importLUT(
        from url: URL,
        audition: Bool = true,
        access: SecurityScopedResourceAccess? = nil
    ) {
        guard CubeLUT.supportedFileExtensions.contains(url.pathExtension.lowercased()) else {
            access?.release()
            reportImportError("Unsupported LUT file type “\(url.pathExtension)”")
            return
        }

        if !importedSourceURLs.contains(where: { Self.canonicalPath($0) == Self.canonicalPath(url) }) {
            importedSourceURLs.append(url)
            persistImportedBookmarks()
        }
        let importedID = Self.canonicalPath(url)
        if hiddenLookIDs.remove(importedID) != nil {
            preferences.set(hiddenLookIDs.sorted(), forKey: Self.hiddenLookIDsKey)
            publishCategories()
        }
        retainSecurityScope(for: url, access: access)

        importTask?.cancel()
        isImporting = true
        importError = nil
        let sources = importedSourceURLs
        importTask = Task {
            let imported = await Self.loadImportedLUTs(sources)
            guard !Task.isCancelled else { return }

            self.isImporting = false
            self.importedLUTs = imported
            let delta = self.publishCategories()

            // The callback is intentionally before `onScanned`: AppViewModel selects the new value,
            // then the delta path re-renders anything an in-place replacement at that path changed.
            if let added = imported.first(where: { Self.canonicalPath($0.url) == Self.canonicalPath(url) }) {
                if audition { self.onImported?(added) }
            } else {
                let detail: String
                do {
                    _ = try CubeLUT(url: url, category: "Imported")
                    detail = "the file was not retained"
                } catch {
                    detail = error.localizedDescription
                }
                self.reportImportError("Could not import “\(url.lastPathComponent)”: \(detail)")
            }
            self.onScanned?(delta)
        }
    }

    /// Remove a user Look from the browser without deleting its source file. Documents that
    /// already use it keep their embedded content and continue rendering from that snapshot.
    func removeLookFromLibrary(_ id: LUTID) {
        guard allLUTs.contains(where: { $0.lutID == id && $0.source != .bundled }) else { return }
        hiddenLookIDs.insert(id.raw)
        preferences.set(hiddenLookIDs.sorted(), forKey: Self.hiddenLookIDsKey)
        let removedURLs = importedSourceURLs.filter { Self.canonicalPath($0) == id.raw }
        if !removedURLs.isEmpty {
            importedSourceURLs.removeAll { Self.canonicalPath($0) == id.raw }
            importedLUTs.removeAll { $0.lutID == id }
            let accesses = importedAccesses.filter { Self.canonicalPath($0.url) == id.raw }
            importedAccesses.removeAll { Self.canonicalPath($0.url) == id.raw }
            accesses.forEach { $0.access.release() }
            persistImportedBookmarks()
        }
        let delta = publishCategories()
        onScanned?(delta)
    }

    /// Re-read explicitly imported resources and the configured folder. This is the safe refresh
    /// boundary for an editor that has an external file replaced in place: it publishes a new table
    /// with the same stable path ID, then asks the renderer to evict its old GPU filter.
    func refresh() {
        reloadImportedLUTs()
        if let folderURL { scan(folderURL) }
    }

    private func reloadImportedLUTs() {
        guard !importedSourceURLs.isEmpty else { return }
        importTask?.cancel()
        isImporting = true
        let sources = importedSourceURLs
        importTask = Task {
            let imported = await Self.loadImportedLUTs(sources)
            guard !Task.isCancelled else { return }
            self.isImporting = false
            self.importedLUTs = imported
            let delta = self.publishCategories()
            self.onScanned?(delta)
        }
    }

    private func reportImportError(_ message: String) {
        importError = message
        onImportError?(message)
    }

    /// Rebuild the canonical browser and return how its content changed since the last publish.
    @discardableResult
    private func publishCategories() -> LookLibraryDelta {
        var byCategory: [String: (name: String, source: LUTSource, luts: [CubeLUT])] = [:]
        for category in bundledCategories + scannedCategories {
            let key = "\(category.source.rawValue):\(category.name)"
            byCategory[key, default: (category.name, category.source, [])].luts.append(contentsOf: category.luts)
        }
        for lut in importedLUTs {
            // An imported file can also live inside the selected folder. One stable ID must produce
            // one browser row, not two rows whose selection would be indistinguishable.
            if !byCategory.values.contains(where: { $0.luts.contains(where: { $0.lutID == lut.lutID }) }) {
                byCategory["user:Imported", default: ("Imported", .user, [])].luts.append(lut)
            }
        }

        categories = byCategory.keys.sorted { lhs, rhs in
            let left = byCategory[lhs]!
            let right = byCategory[rhs]!
            if left.source != right.source { return left.source == .bundled }
            if left.source == .bundled {
                return Self.starterCategoryPrecedes(left.name, right.name)
            }
            return left.name.localizedStandardCompare(right.name) == .orderedAscending
        }.compactMap { key in
            guard let group = byCategory[key] else { return nil }
            let luts = sortedLooks(group.luts)
            return luts.isEmpty ? nil : Category(
                id: key,
                name: group.name,
                luts: luts,
                source: group.source
            )
        }
        categories = categories.compactMap { category in
            let visible = category.luts.filter { !hiddenLookIDs.contains($0.lutID.raw) }
            guard !visible.isEmpty else { return nil }
            return Category(id: category.id, name: category.name, luts: visible, source: category.source)
        }
        allLUTs = categories.flatMap(\.luts)
        libraryRevision &+= 1

        let published = LookLibrarySnapshot(looks: allLUTs)
        let delta = published.delta(from: snapshot)
        snapshot = published
        return delta
    }

    private func sortedLooks(source: LUTSource? = nil, excluding: LUTSource? = nil) -> [CubeLUT] {
        sortedLooks(allLUTs.filter { look in
            if let source, look.source != source { return false }
            if let excluding, look.source == excluding { return false }
            return true
        })
    }

    private func sortedLooks(_ looks: [CubeLUT]) -> [CubeLUT] {
        looks.sorted { left, right in
            let nameOrder = left.name.localizedStandardCompare(right.name)
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return left.lutID.raw < right.lutID.raw
        }
    }

    private func retainSecurityScope(
        for url: URL,
        access: SecurityScopedResourceAccess? = nil
    ) {
        guard !importedAccesses.contains(where: {
            Self.canonicalPath($0.url) == Self.canonicalPath(url)
        }) else {
            access?.release()
            return
        }
        guard let retained = access ?? SecurityScopedResourceAccess.startAccessing(url) else {
            return
        }
        importedAccesses.append(ImportedAccess(url: url, access: retained))
    }

    private func restoreImportedLUTs() {
        let records = preferences.array(forKey: Self.importedBookmarksKey) as? [Data] ?? []
        for data in records {
            var isStale = false
            guard let url = try? SecurityScopedBookmark.resolve(data, isStale: &isStale) else { continue }
            retainSecurityScope(for: url)
            if isStale { persistImportedBookmarks() }
            if !importedSourceURLs.contains(where: { Self.canonicalPath($0) == Self.canonicalPath(url) }) {
                importedSourceURLs.append(url)
            }
        }
        let paths = preferences.array(forKey: Self.importedPathsKey) as? [String] ?? []
        for path in paths {
            let url = URL(fileURLWithPath: path)
            guard FileManager.default.fileExists(atPath: url.path),
                !importedSourceURLs.contains(where: { Self.canonicalPath($0) == Self.canonicalPath(url) })
            else { continue }
            importedSourceURLs.append(url)
        }
        guard !importedSourceURLs.isEmpty else { return }
        reloadImportedLUTs()
    }

    private func persistImportedBookmarks() {
        let bookmarks = importedSourceURLs.compactMap { url -> Data? in
            try? SecurityScopedBookmark.create(for: url)
        }
        preferences.set(bookmarks, forKey: Self.importedBookmarksKey)
        preferences.set(importedSourceURLs.map { Self.canonicalPath($0) }, forKey: Self.importedPathsKey)
    }

    private enum ScanOutcome {
        case success([Category])
        case failure(String)
    }

    /// The blocking half of `scan`. Pure: takes a folder, returns categories.
    /// `nonisolated` so it can run on a background executor.
    @concurrent private static func scanOffActor(
        _ folder: URL, access: SecurityScopedResourceAccess?
    ) async -> ScanOutcome {
        withExtendedLifetime(access) { scanSync(folder) }
    }

    @concurrent private static func loadImportedLUTs(_ sources: [URL]) async -> [CubeLUT] {
        sources.compactMap { try? CubeLUT(url: $0, category: "Imported") }
    }

    private nonisolated static func scanSync(_ folder: URL) -> ScanOutcome {
        var categoryMap: [String: [CubeLUT]] = [:]

        // `enumerator(at:)` hands back a live-but-empty enumerator for a folder
        // that has been moved or deleted, so a nil check alone would report
        // "no LUTs" for what is really a missing folder — the most likely
        // failure, since the folder is restored from a bookmark each launch.
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return .failure("Can't find “\(folder.lastPathComponent)” — it may have been moved or renamed.")
        }
        guard fm.isReadableFile(atPath: folder.path) else {
            return .failure("No permission to read “\(folder.lastPathComponent)”.")
        }
        guard let enumerator = fm.enumerator(
            at: folder,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return .failure("Can't read “\(folder.lastPathComponent)”.")
        }

        // Resolve symlinks on both sides so the category math holds even when
        // the root is itself a symlink (matches the package import file walk).
        let rootPath = folder.resolvingSymlinksInPath().path
        var skipped = 0

        while let fileURL = enumerator.nextObject() as? URL {
            if Task.isCancelled { return .success([]) }
            guard CubeLUT.supportedFileExtensions.contains(fileURL.pathExtension.lowercased()) else { continue }

            // Determine category from the path relative to the root.
            let path = fileURL.resolvingSymlinksInPath().path
            let relativePath = path.hasPrefix(rootPath)
                ? String(path.dropFirst(rootPath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                : fileURL.lastPathComponent
            let components = relativePath.split(separator: "/")
            let category = components.count > 1 ? String(components[0]) : "General"

            do {
                let lut = try CubeLUT(url: fileURL, category: category, source: .user)
                categoryMap[category, default: []].append(lut)
            } catch {
                skipped += 1
                Self.log.error("Skipping LUT \(fileURL.lastPathComponent, privacy: .private): \(error, privacy: .private)")
            }
        }

        var cats: [Category] = []
        for key in categoryMap.keys.sorted() {
            let sorted = categoryMap[key]!.sorted { $0.name < $1.name }
            cats.append(Category(id: key, name: key, luts: sorted))
        }

        if cats.isEmpty {
            return .failure(skipped > 0
                ? "No readable .cube files (or text-based .look files) in “\(folder.lastPathComponent)” (\(skipped) could not be parsed)."
                : "No .cube files (or text-based .look files) in “\(folder.lastPathComponent)”.")
        }
        return .success(cats)
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }
}
