import Foundation
import Observation

/// The two folder defaults that affect operations started after the setting changes.
public enum KromoraFolderKind: String, CaseIterable, Codable, Sendable {
    case source
    case export

    public var title: String {
        switch self {
        case .source: return "Default Source / Import Folder"
        case .export: return "Default Export Folder"
        }
    }

    var legacyKey: String {
        switch self {
        case .source: return "Lumo.defaultSourceFolderBookmark"
        case .export: return "Lumo.defaultExportFolderBookmark"
        }
    }
}

/// A deliberately small status model for Settings and for panel-free tests. The bookmark remains
/// stored when a folder becomes unavailable, so the user can recover it without losing a preference.
public enum KromoraFolderAvailability: String, Codable, Sendable, Equatable {
    case notConfigured
    case available
    case unavailable
    case inaccessible
}

public struct KromoraFolderStatus: Sendable, Equatable {
    public let kind: KromoraFolderKind
    public let availability: KromoraFolderAvailability
    public let displayName: String?
    public let url: URL?

    public var isConfigured: Bool { availability != .notConfigured }
    public var isAvailable: Bool { availability == .available }

    static func notConfigured(_ kind: KromoraFolderKind) -> Self {
        Self(kind: kind, availability: .notConfigured, displayName: nil, url: nil)
    }
}

public struct KromoraFolderTestResult: Sendable, Equatable {
    public let status: KromoraFolderStatus
    public let message: String

    public var isUsable: Bool { status.isAvailable }
}

/// Persistent application preferences. Values use namespaced UserDefaults keys and a schema version;
/// workflow-owned bookmarks and unrelated settings are never replaced by a settings write.
///
/// This is an application settings store, not a SwiftUI/AppKit view model. Folder bookmark and
/// accessibility work is kept in Foundation/FileManager seams so the Settings view can remain the
/// only owner of folder-panel presentation.
@MainActor
@Observable
public final class KromoraSettings {
    public static let currentSchemaVersion = 1

    private enum Key {
        static let schemaVersion = "Kromora.settings.schemaVersion"
        static let alwaysDarkMode = "Kromora.settings.alwaysDarkMode"
        static let appearanceMode = "Kromora.settings.appearanceMode"
        static let showPhotoNames = "Kromora.settings.showPhotoNames"
        static let openFirstPhotoWhenEnteringEdit = "Kromora.settings.openFirstPhotoWhenEnteringEdit"
        static let showClippingAlerts = "Kromora.settings.showClippingAlerts"
        static let sourceFolder = "Kromora.settings.defaultSourceFolder"
        static let exportFolder = "Kromora.settings.defaultExportFolder"
        static let lastCopyCategories = "Kromora.settings.lastCopyCategories"
        static let maskOverlayAppearance = "Kromora.settings.maskOverlayAppearance"
        static let pencilOnlyDrawing = "Kromora.settings.pencilOnlyDrawing"
        static let legacyDarkMode = "Lumo.alwaysDarkMode"
    }

    private struct PersistedFolder: Codable, Equatable {
        let bookmarkData: Data
        let displayName: String
        let pathHint: String
    }

    /// The app-shell appearance. A stored mode wins; otherwise the retired Boolean maps `true` to
    /// Dark and `false` or absent to System.
    public var appearanceMode: KromoraAppearanceMode {
        didSet {
            guard appearanceMode != oldValue else { return }
            preferences.set(appearanceMode.rawValue, forKey: Key.appearanceMode)
            onAppearanceModeChange?(appearanceMode)
        }
    }

    public var showPhotoNames: Bool {
        didSet {
            guard showPhotoNames != oldValue else { return }
            preferences.set(showPhotoNames, forKey: Key.showPhotoNames)
        }
    }

    /// Draws the highlight and shadow clipping counts on the photo. Off until chosen from the
    /// View menu; the histogram header still shows the same counts.
    public var showClippingAlerts: Bool {
        didSet {
            guard showClippingAlerts != oldValue else { return }
            preferences.set(showClippingAlerts, forKey: Key.showClippingAlerts)
        }
    }

    /// When enabled, fingers navigate the canvas and only Apple Pencil draws on iPad.
    public var pencilOnlyDrawing: Bool {
        didSet {
            guard pencilOnlyDrawing != oldValue else { return }
            preferences.set(pencilOnlyDrawing, forKey: Key.pencilOnlyDrawing)
        }
    }

    /// When Edit is entered with no library selection, open the first photo. Off leaves Edit
    /// unavailable until a photo is chosen.
    public var openFirstPhotoWhenEnteringEdit: Bool {
        didSet {
            guard openFirstPhotoWhenEnteringEdit != oldValue else { return }
            preferences.set(openFirstPhotoWhenEnteringEdit, forKey: Key.openFirstPhotoWhenEnteringEdit)
        }
    }

    /// The last confirmed selective-copy checklist. An absent value deliberately means all
    /// categories, preserving Copy All behavior for existing profiles and first launch.
    var lastCopyCategories: Set<EditClipboardPayload.Category> {
        get {
            guard let raw = preferences.array(forKey: Key.lastCopyCategories) as? [String] else {
                return Set(EditClipboardPayload.Category.allCases)
            }
            return Set(raw.compactMap(EditClipboardPayload.Category.init(rawValue:)))
        }
        set {
            preferences.set(newValue.map(\.rawValue).sorted(), forKey: Key.lastCopyCategories)
        }
    }

    /// How mask overlays look in the Masking inspector. A display preference shared by every
    /// photo; it never changes an edit or an export.
    var maskOverlayAppearance: MaskOverlayAppearance {
        didSet {
            guard maskOverlayAppearance != oldValue else { return }
            guard let data = try? JSONEncoder().encode(maskOverlayAppearance) else { return }
            preferences.set(data, forKey: Key.maskOverlayAppearance)
            onMaskOverlayAppearanceChange?(maskOverlayAppearance)
        }
    }

    /// Invoked synchronously after the new appearance mode is stored, so a consumer can apply it
    /// in the same call as the assignment.
    @ObservationIgnored var onAppearanceModeChange: ((KromoraAppearanceMode) -> Void)?
    /// Invoked synchronously after the new overlay appearance is stored and persisted.
    @ObservationIgnored var onMaskOverlayAppearanceChange: ((MaskOverlayAppearance) -> Void)?

    private static func storedMaskOverlayAppearance(in preferences: UserDefaults)
        -> MaskOverlayAppearance
    {
        guard let data = preferences.data(forKey: Key.maskOverlayAppearance) else {
            return .standard
        }
        return (try? JSONDecoder().decode(MaskOverlayAppearance.self, from: data)) ?? .standard
    }

    public private(set) var sourceFolderStatus: KromoraFolderStatus
    public private(set) var exportFolderStatus: KromoraFolderStatus

    /// The app-owned location for user-created and imported Looks. Bundled Looks, if added later,
    /// remain a separate resource and are never mixed into this directory.
    public let userLookFolderURL: URL
    public var canonicalUserLookFolderURL: URL { userLookFolderURL }

    @ObservationIgnored let preferences: UserDefaults
    @ObservationIgnored private let fileManager: FileManager
    @ObservationIgnored private var records: [KromoraFolderKind: PersistedFolder] = [:]
    @ObservationIgnored private var retainedAccess: [KromoraFolderKind: SecurityScopedResourceAccess] = [:]

    public convenience init() {
        self.init(preferences: .standard)
    }

    init(
        preferences: UserDefaults = .standard,
        userLookFolderURL: URL? = nil,
        fileManager: FileManager = .default
    ) {
        self.preferences = preferences
        self.fileManager = fileManager
        self.userLookFolderURL = userLookFolderURL ?? Self.defaultUserLookFolderURL(fileManager: fileManager)
        self.appearanceMode = Self.storedAppearanceMode(in: preferences)
        // An absent key means the user has never chosen a value. Keep an explicit stored choice,
        // including `true`, so changing the default does not override an opt-in.
        self.showPhotoNames = preferences.object(forKey: Key.showPhotoNames) as? Bool ?? false
        self.openFirstPhotoWhenEnteringEdit =
            preferences.object(forKey: Key.openFirstPhotoWhenEnteringEdit) as? Bool ?? false
        self.showClippingAlerts = preferences.object(forKey: Key.showClippingAlerts) as? Bool ?? false
        self.pencilOnlyDrawing = preferences.object(forKey: Key.pencilOnlyDrawing) as? Bool ?? false
        self.maskOverlayAppearance = Self.storedMaskOverlayAppearance(in: preferences)
        self.sourceFolderStatus = .notConfigured(.source)
        self.exportFolderStatus = .notConfigured(.export)

        migrateIfNeeded()
        // Migration may have supplied the appearance value.
        self.appearanceMode = Self.storedAppearanceMode(in: preferences)
        self.showPhotoNames = preferences.object(forKey: Key.showPhotoNames) as? Bool ?? false
        self.openFirstPhotoWhenEnteringEdit =
            preferences.object(forKey: Key.openFirstPhotoWhenEnteringEdit) as? Bool ?? false
        self.showClippingAlerts = preferences.object(forKey: Key.showClippingAlerts) as? Bool ?? false
        self.pencilOnlyDrawing = preferences.object(forKey: Key.pencilOnlyDrawing) as? Bool ?? false
        loadRecords()
        refreshFolderStatus()
    }

    deinit {
        for access in retainedAccess.values {
            access.release()
        }
    }

    public static func defaultUserLookFolderURL(fileManager: FileManager = .default) -> URL {
        KromoraStorage.defaultUserLookDirectory(fileManager: fileManager)
    }

    public var defaultSourceFolderURL: URL? { sourceFolderStatus.url }
    /// An explicit export-folder bookmark wins. A clean profile gets a visible Pictures-based
    /// destination rather than an implicit hidden Application Support location.
    public var defaultExportFolderURL: URL? {
        exportFolderStatus.url ?? KromoraStorage.defaultExportDirectory(fileManager: fileManager)
    }

    public var defaultExportDestinationURL: URL {
        exportFolderStatus.url ?? KromoraStorage.defaultExportDirectory(fileManager: fileManager)
    }

    /// Prepare the clean-profile export destination immediately before a save panel opens. The
    /// folder is visible in Pictures and is not created merely by reading Settings.
    @discardableResult
    public func ensureDefaultExportFolder() -> URL? {
        guard !exportFolderStatus.isConfigured else { return exportFolderStatus.url }
        let url = KromoraStorage.defaultExportDirectory(fileManager: fileManager)
        do {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            return fileManager.isWritableFile(atPath: url.path) ? url : nil
        } catch {
            return nil
        }
    }

    /// The edit store may not create its persistent file until the first successful save. A
    /// requested on-disk URL is therefore only revealable once the file exists.
    public static func revealableEditDatabaseURL(
        for url: URL?, fileManager: FileManager = .default
    ) -> URL? {
        guard let url, fileManager.fileExists(atPath: url.path) else { return nil }
        return url
    }

    public func status(for kind: KromoraFolderKind) -> KromoraFolderStatus {
        kind == .source ? sourceFolderStatus : exportFolderStatus
    }

    /// Save a user-selected folder as a security-scoped bookmark. This is the panel-independent seam
    /// used by Settings tests; the Settings view owns the AppKit folder panel itself.
    @discardableResult
    public func setDefaultFolder(_ url: URL, for kind: KromoraFolderKind) -> Bool {
        setDefaultFolder(url, for: kind, access: nil)
    }

    /// Internal handoff for an Open-panel selection whose access is already active. The Settings
    /// owner retains that grant for the selected default instead of starting a second scope.
    @discardableResult
    func setDefaultFolder(
        _ url: URL,
        for kind: KromoraFolderKind,
        access: SecurityScopedResourceAccess?
    ) -> Bool {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return false
        }
        do {
            let bookmark = try SecurityScopedBookmark.create(for: url)
            records[kind] = PersistedFolder(
                bookmarkData: bookmark,
                displayName: url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent,
                pathHint: url.path
            )
            persist(record: records[kind], for: kind)
            let retained = retainAccess(to: url, for: kind, access: access)
            let usable = retained
                && (kind == .source
                    ? fileManager.isReadableFile(atPath: url.path)
                    : fileManager.isWritableFile(atPath: url.path))
            updateStatus(for: kind, availability: usable ? .available : .inaccessible, url: usable ? url : nil)
            return usable
        } catch {
            return false
        }
    }

    public func resetDefaultFolder(_ kind: KromoraFolderKind) {
        retainedAccess.removeValue(forKey: kind)?.release()
        records.removeValue(forKey: kind)
        preferences.removeObject(forKey: key(for: kind))
        updateStatus(for: kind, availability: .notConfigured, url: nil)
    }

    /// Re-resolve a bookmark and refresh it only after access succeeds. A failed resolution leaves the
    /// old bytes intact, which is important for a disconnected drive or a later relink.
    public func refreshFolderStatus() {
        for kind in KromoraFolderKind.allCases {
            guard let record = records[kind] else {
                updateStatus(for: kind, availability: .notConfigured, url: nil)
                continue
            }
            var stale = false
            guard let url = try? SecurityScopedBookmark.resolve(record.bookmarkData, isStale: &stale) else {
                updateStatus(for: kind, availability: .unavailable, url: nil)
                continue
            }

            guard retainAccess(to: url, for: kind) else {
                updateStatus(for: kind, availability: .inaccessible, url: nil)
                continue
            }
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                updateStatus(for: kind, availability: .unavailable, url: nil)
                continue
            }
            let hasRequiredPermission = kind == .source
                ? fileManager.isReadableFile(atPath: url.path)
                : fileManager.isWritableFile(atPath: url.path)
            guard hasRequiredPermission else {
                updateStatus(for: kind, availability: .inaccessible, url: nil)
                continue
            }

            // Only replace a stale record once the resolved resource is usable. The preference is
            // therefore recoverable even if a drive is unavailable during launch.
            if stale, let fresh = try? SecurityScopedBookmark.create(for: url) {
                let refreshed = PersistedFolder(
                    bookmarkData: fresh, displayName: record.displayName, pathHint: url.path
                )
                records[kind] = refreshed
                persist(record: refreshed, for: kind)
            }
            updateStatus(for: kind, availability: .available, url: url)
        }
    }

    public func testDefaultFolder(_ kind: KromoraFolderKind) -> KromoraFolderTestResult {
        refreshFolderStatus()
        let current = status(for: kind)
        switch current.availability {
        case .notConfigured:
            return KromoraFolderTestResult(status: current, message: "No default folder is configured.")
        case .unavailable:
            return KromoraFolderTestResult(
                status: current,
                message: (current.displayName ?? "The configured folder")
                    + " is unavailable. Choose it again to restore access."
            )
        case .inaccessible:
            return KromoraFolderTestResult(
                status: current,
                message: "Kromora cannot access " + (current.displayName ?? "the configured folder")
                    + ". Choose it again to grant permission."
            )
        case .available:
            let action = kind == .source ? "read" : "write"
            return KromoraFolderTestResult(
                status: current,
                message: "Ready to " + action + " " + (current.displayName ?? "this folder")
                    + " for future operations."
            )
        }
    }

    /// Create the app-owned Look directory when supported. This location is not a user-selected
    /// bookmark, so it does not require security-scoped access.
    @discardableResult
    public func ensureUserLookFolder() -> URL? {
        do {
            try fileManager.createDirectory(at: userLookFolderURL, withIntermediateDirectories: true)
            return fileManager.isWritableFile(atPath: userLookFolderURL.path) ? userLookFolderURL : nil
        } catch {
            return nil
        }
    }

    private static func storedAppearanceMode(in preferences: UserDefaults) -> KromoraAppearanceMode {
        if let raw = preferences.string(forKey: Key.appearanceMode),
           let mode = KromoraAppearanceMode(rawValue: raw) {
            return mode
        }
        return KromoraAppearanceMode(alwaysDarkMode: preferences.object(forKey: Key.alwaysDarkMode) as? Bool ?? false)
    }

    private func migrateIfNeeded() {
        let version = preferences.integer(forKey: Key.schemaVersion)
        guard version < Self.currentSchemaVersion else { return }

        migrateValue(from: "Lumo.settings.alwaysDarkMode", to: Key.alwaysDarkMode)
        migrateValue(from: "Lumo.settings.showPhotoNames", to: Key.showPhotoNames)
        migrateValue(from: "Lumo.settings.defaultSourceFolder", to: Key.sourceFolder)
        migrateValue(from: "Lumo.settings.defaultExportFolder", to: Key.exportFolder)
        if preferences.object(forKey: Key.alwaysDarkMode) == nil,
           let old = preferences.object(forKey: Key.legacyDarkMode) as? Bool {
            preferences.set(old, forKey: Key.alwaysDarkMode)
        }
        // A previous release's current source/Look bookmarks are safe seeds for the new future
        // operation defaults. The original keys remain untouched for their owning workflows.
        migrateLegacyBookmark("imageSourceFolderBookmark", to: .source)
        for kind in KromoraFolderKind.allCases {
            migrateLegacyBookmark(kind.legacyKey, to: kind)
        }
        preferences.set(Self.currentSchemaVersion, forKey: Key.schemaVersion)
    }

    private func migrateValue(from oldKey: String, to newKey: String) {
        guard preferences.object(forKey: newKey) == nil,
              let value = preferences.object(forKey: oldKey) else { return }
        preferences.set(value, forKey: newKey)
    }

    private func migrateLegacyBookmark(_ oldKey: String, to kind: KromoraFolderKind) {
        guard preferences.data(forKey: key(for: kind)) == nil,
              let data = preferences.data(forKey: oldKey) else { return }
        var stale = false
        let url = try? SecurityScopedBookmark.resolve(data, isStale: &stale)
        let displayName = url?.lastPathComponent ?? "Configured folder"
        let path = url?.path ?? displayName
        let record = PersistedFolder(bookmarkData: data, displayName: displayName, pathHint: path)
        persist(record: record, for: kind)
    }

    private func loadRecords() {
        for kind in KromoraFolderKind.allCases {
            guard let data = preferences.data(forKey: key(for: kind)),
                  let record = try? JSONDecoder().decode(PersistedFolder.self, from: data) else { continue }
            records[kind] = record
        }
    }

    private func persist(record: PersistedFolder?, for kind: KromoraFolderKind) {
        guard let record, let data = try? JSONEncoder().encode(record) else { return }
        preferences.set(data, forKey: key(for: kind))
    }

    private func key(for kind: KromoraFolderKind) -> String {
        kind == .source ? Key.sourceFolder : Key.exportFolder
    }

    @discardableResult
    private func retainAccess(
        to url: URL,
        for kind: KromoraFolderKind,
        access: SecurityScopedResourceAccess? = nil
    ) -> Bool {
        if retainedAccess[kind]?.url == url {
            access?.release()
            return true
        }
        retainedAccess.removeValue(forKey: kind)?.release()
        guard let newAccess = access ?? SecurityScopedResourceAccess.startAccessing(url) else {
            return false
        }
        retainedAccess[kind] = newAccess
        return true
    }

    private func updateStatus(
        for kind: KromoraFolderKind,
        availability: KromoraFolderAvailability,
        url: URL?
    ) {
        let name = records[kind]?.displayName
        let status = KromoraFolderStatus(kind: kind, availability: availability, displayName: name, url: url)
        if kind == .source { sourceFolderStatus = status } else { exportFolderStatus = status }
    }
}
