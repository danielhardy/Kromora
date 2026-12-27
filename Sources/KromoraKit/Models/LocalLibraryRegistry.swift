import Foundation
import os.lock

/// Provenance recorded when an instance is registered. Display and comparison evidence only:
/// checkpoint equality relies on verified content, never on a claimed source identity.
struct LocalLibraryInstanceProvenance: Codable, Equatable, Sendable {
    var sourceInstanceID: UUID?
    var sourceInstallationID: UUID?
    var checkpointDigest: String?
}

/// One registered local library instance. The logical library ID from the package manifest
/// is retained across verified copies; the instance ID identifies this device's local copy.
/// Two entries may share a logical ID and must never share a root or an index.
struct LocalLibraryInstanceEntry: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        /// App-owned package under the Libraries root, named by instance ID.
        case appLocal
        /// Kromora's iOS starter package at its stable Documents location.
        case mobileDefault
        /// User-chosen package outside app-owned storage (the existing Mac library choice).
        case external
    }

    let instanceID: UUID
    let logicalLibraryID: UUID
    var kind: Kind
    var displayName: String?
    /// App-local entries only: root relative to the registry root.
    var relativeRootPath: String?
    /// External entries: standardized absolute path of the registered root.
    var rootPath: String?
    /// External entries: bookmark minted for the registered root, when the caller had one.
    var rootBookmark: Data?
    /// Opaque volume/file identifiers of the registered root, for displaced-root detection.
    var volumeIdentifier: String?
    var fileIdentifier: String?
    var provenance: LocalLibraryInstanceProvenance?
    let registeredAt: Date
}

/// A fully loaded registry file. Entries are kept sorted by instance ID so the persisted
/// form is deterministic for a given set of registrations.
struct LocalLibraryRegistrySnapshot: Codable, Equatable, Sendable {
    var schemaVersion: Int = LocalLibraryRegistry.currentSchemaVersion
    var installationID: UUID
    var activeInstanceID: UUID?
    var entries: [LocalLibraryInstanceEntry] = []

    func entry(for instanceID: UUID) -> LocalLibraryInstanceEntry? {
        entries.first { $0.instanceID == instanceID }
    }
}

/// A registered instance resolved to a concrete root. `access` keeps a resolved external
/// bookmark's scope alive for as long as the caller holds the resolution.
struct ResolvedLocalLibraryInstance: Sendable {
    let entry: LocalLibraryInstanceEntry
    let url: URL
    let access: SecurityScopedResourceAccess?

    var instanceID: UUID { entry.instanceID }
    var logicalLibraryID: UUID { entry.logicalLibraryID }
}

enum LocalLibraryRegistryError: Error, Equatable, LocalizedError {
    case invalidPackage(name: String)
    case logicalIDMismatch(instanceID: UUID?, expected: UUID, actual: UUID)
    case missingPackage(instanceID: UUID)
    case displacedPackage(instanceID: UUID)
    case rootOutsideOwnedStorage(instanceID: UUID)
    case duplicateRoot(instanceID: UUID)
    case instanceConflict(instanceID: UUID)
    case unknownInstance(UUID)
    case noActiveInstance
    case activeInstanceCannotDelete
    case unsupportedSchemaVersion(Int)
    case corruptRegistry(String)
    case externalInstancesUnsupported

    var errorDescription: String? {
        switch self {
        case .invalidPackage(let name):
            return "\u{201C}\(name)\u{201D} is not a valid Kromora library package."
        case .logicalIDMismatch:
            return "The package at the registered location is a different library than expected."
        case .missingPackage:
            return "A registered local library is missing. Kromora did not create a replacement."
        case .displacedPackage:
            return "The library at the registered location has been replaced or moved unexpectedly."
        case .rootOutsideOwnedStorage:
            return "A writable local library must live in Kromora's app-owned storage."
        case .duplicateRoot:
            return "That library location is already registered as another local instance."
        case .instanceConflict(let instanceID):
            return "Local instance \(instanceID.uuidString) is already registered differently."
        case .unknownInstance(let instanceID):
            return "Unknown local library instance \(instanceID.uuidString)."
        case .noActiveInstance:
            return "No local library instance is selected."
        case .activeInstanceCannotDelete:
            return "Open another library before deleting this one."
        case .unsupportedSchemaVersion(let version):
            return "The local library registry schema \(version) is not supported by this version."
        case .corruptRegistry:
            return "The local library registry could not be read."
        case .externalInstancesUnsupported:
            return "External library instances are only available on Mac."
        }
    }
}

/// Device-local registry of library instances, persisted outside every package.
///
/// The registry establishes instance identity: the path and display name do not. Registration
/// happens only after a package has been validated, and a registered root that is missing or
/// displaced fails closed instead of silently creating or substituting a library. App-local
/// (writable) instances must live under the app-owned Libraries root, so a provider-backed
/// location can never be opened as a writable instance through this registry; external
/// entries exist only for the established Mac library choice. The registry file is a local
/// operational record, not package data, and is never part of a transferred package.
struct LocalLibraryRegistry: Sendable {
    static let currentSchemaVersion = 1

    /// Serializes read-modify-write cycles. Validation runs outside the lock; only the
    /// duplicate checks and the atomic save hold it.
    private static let diskLock = NSLock()

    /// The projection root holding `LibraryRegistry.json`, `Libraries/`, and `Indexes/`.
    let rootURL: URL

    init(rootURL: URL) {
        self.rootURL = rootURL.standardizedFileURL
    }

    init(fileManager: FileManager = .default) {
        self.init(rootURL: KromoraStorage.projectionRoot(fileManager: fileManager))
    }

    var registryURL: URL { KromoraStorage.registryURL(in: rootURL) }
    var librariesRootURL: URL { KromoraStorage.librariesRoot(in: rootURL) }

    func packageURL(forInstanceID instanceID: UUID) -> URL {
        KromoraStorage.libraryPackageURL(forInstanceID: instanceID, in: rootURL)
    }

    /// Where an app-managed entry's package lives. The mobile default sits outside Libraries/.
    func managedPackageURL(for entry: LocalLibraryInstanceEntry) -> URL {
        entry.kind == .mobileDefault
            ? KromoraStorage.defaultPortableLibraryPackageURL
            : packageURL(forInstanceID: entry.instanceID)
    }

    func indexURL(forInstanceID instanceID: UUID) -> URL {
        KromoraStorage.indexURL(forInstanceID: instanceID, in: rootURL)
    }

    func legacyIndexURL(forLogicalID logicalID: UUID) -> URL {
        KromoraStorage.indexURL(for: logicalID, in: rootURL)
    }

    /// The canonical app-local root for an instance, with symlinks resolved on both sides so
    /// a `/tmp` alias cannot disguise an owned or an outside path.
    private func canonicalPackageURL(forInstanceID instanceID: UUID) -> URL {
        packageURL(forInstanceID: instanceID).resolvingSymlinksInPath()
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func isSymbolicLink(at url: URL) -> Bool {
        (try? FileManager.default.destinationOfSymbolicLink(atPath: url.standardizedFileURL.path)) != nil
    }

    private struct RootIdentity: Equatable {
        var volume: String?
        var file: String?
    }

    private static func rootIdentity(at url: URL) -> RootIdentity {
        let values = try? url.resourceValues(forKeys: [
            .volumeIdentifierKey, .fileResourceIdentifierKey,
        ])
        return RootIdentity(
            volume: values?.volumeIdentifier.map { String(describing: $0) },
            file: values?.fileResourceIdentifier.map { String(describing: $0) })
    }

    private static func sameRoot(
        _ entry: LocalLibraryInstanceEntry, path: String, identity: RootIdentity
    ) -> Bool {
        if let rootPath = entry.rootPath, Self.canonicalPath(URL(fileURLWithPath: rootPath)) == path
        {
            return true
        }
        guard entry.volumeIdentifier != nil, entry.fileIdentifier != nil,
            identity.volume != nil, identity.file != nil
        else { return false }
        return entry.volumeIdentifier == identity.volume && entry.fileIdentifier == identity.file
    }

    // MARK: - Persistence

    /// Loads the registry. A missing file is an empty registry with a fresh installation ID
    /// persisted immediately so even read-only callers observe a stable installation ID; a
    /// present but unreadable, duplicated, or dangling file fails closed.
    func loadSnapshot() throws -> LocalLibraryRegistrySnapshot {
        Self.diskLock.lock()
        defer { Self.diskLock.unlock() }
        return try loadSnapshotWhileLocked()
    }

    private func loadSnapshotWhileLocked() throws -> LocalLibraryRegistrySnapshot {
        guard FileManager.default.fileExists(atPath: registryURL.path) else {
            let snapshot = LocalLibraryRegistrySnapshot(installationID: UUID())
            try save(snapshot)
            return snapshot
        }
        let snapshot: LocalLibraryRegistrySnapshot
        do {
            snapshot = try JSONDecoder().decode(
                LocalLibraryRegistrySnapshot.self, from: Data(contentsOf: registryURL))
        } catch {
            throw LocalLibraryRegistryError.corruptRegistry(error.localizedDescription)
        }
        guard snapshot.schemaVersion == Self.currentSchemaVersion else {
            throw LocalLibraryRegistryError.unsupportedSchemaVersion(snapshot.schemaVersion)
        }
        var seen = Set<UUID>()
        for entry in snapshot.entries {
            guard seen.insert(entry.instanceID).inserted else {
                throw LocalLibraryRegistryError.corruptRegistry("duplicate instance entry")
            }
        }
        if let active = snapshot.activeInstanceID, snapshot.entry(for: active) == nil {
            throw LocalLibraryRegistryError.corruptRegistry("active instance is not registered")
        }
        return snapshot
    }

    private func save(_ snapshot: LocalLibraryRegistrySnapshot) throws {
        var snapshot = snapshot
        snapshot.schemaVersion = Self.currentSchemaVersion
        snapshot.entries.sort { $0.instanceID.uuidString < $1.instanceID.uuidString }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try FileManager.default.createDirectory(
            at: rootURL, withIntermediateDirectories: true)
        try encoder.encode(snapshot).write(to: registryURL, options: .atomic)
    }

    /// Runs a load-modify-save cycle under the disk lock.
    private func mutate<T>(
        _ transform: (inout LocalLibraryRegistrySnapshot) throws -> T
    ) throws -> T {
        Self.diskLock.lock()
        defer { Self.diskLock.unlock() }
        var snapshot = try loadSnapshotWhileLocked()
        let result = try transform(&snapshot)
        try save(snapshot)
        return result
    }

    // MARK: - Validation and registration

    /// Structural validation shared by every registration path: the folder must be a
    /// directory holding a package that opens (manifest plus every membership shard), and
    /// its logical ID must match the caller's expectation when one is given. Nothing is
    /// registered by callers until this returns.
    private static func validatedLogicalID(
        at url: URL, instanceID: UUID?, expectedLogicalID: UUID?
    ) throws -> UUID {
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
            isDirectory.boolValue
        else {
            throw LocalLibraryRegistryError.invalidPackage(name: url.lastPathComponent)
        }
        let package: PortableLibraryPackage
        do {
            package = try PortableLibraryPackage.open(at: url)
        } catch {
            throw LocalLibraryRegistryError.invalidPackage(name: url.lastPathComponent)
        }
        let actual = package.manifest.libraryID
        if let expectedLogicalID, expectedLogicalID != actual {
            throw LocalLibraryRegistryError.logicalIDMismatch(
                instanceID: instanceID, expected: expectedLogicalID, actual: actual)
        }
        return actual
    }

    /// Creates a new app-local instance: allocates a fresh instance ID and logical library
    /// ID, creates the package at the canonical owned root, validates it, and only then
    /// registers it. An existing root is never overwritten; a registration failure removes
    /// the just-created package so no unregistered writable library is left behind.
    func createInstance(
        instanceID: UUID = UUID(),
        logicalLibraryID: UUID = UUID(),
        displayName: String? = nil,
        provenance: LocalLibraryInstanceProvenance? = nil
    ) throws -> LocalLibraryInstanceEntry {
        let url = packageURL(forInstanceID: instanceID)
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw LocalLibraryRegistryError.instanceConflict(instanceID: instanceID)
        }
        try FileManager.default.createDirectory(
            at: librariesRootURL, withIntermediateDirectories: true)
        var manifest = PortablePackageManifest()
        manifest.libraryID = logicalLibraryID
        _ = try PortableLibraryPackage.create(at: url, manifest: manifest)
        do {
            return try registerAppLocalPackage(
                at: url, instanceID: instanceID, displayName: displayName, provenance: provenance)
        } catch {
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    /// Registers an already-staged package as an app-local instance. The package must sit at
    /// the canonical owned root for its instance ID; any other location (including a
    /// provider-backed path) is refused before the package is even opened.
    func registerAppLocalPackage(
        at url: URL,
        instanceID: UUID,
        displayName: String? = nil,
        expectedLogicalID: UUID? = nil,
        provenance: LocalLibraryInstanceProvenance? = nil
    ) throws -> LocalLibraryInstanceEntry {
        let ownedURL = packageURL(forInstanceID: instanceID)
        guard !Self.isSymbolicLink(at: ownedURL), !Self.isSymbolicLink(at: url),
            Self.canonicalPath(url) == Self.canonicalPath(ownedURL)
        else {
            throw LocalLibraryRegistryError.rootOutsideOwnedStorage(instanceID: instanceID)
        }
        return try register(
            instanceID: instanceID, kind: .appLocal, at: url, bookmark: nil,
            displayName: displayName, expectedLogicalID: expectedLogicalID, provenance: provenance)
    }

    /// Registers the iOS starter package at its stable Documents location. This exact path
    /// is the only package outside Libraries/ that receives mobile session-lock recovery.
    /// No absolute path is recorded: iOS can move the app's data container across updates
    /// and device restores, so the entry always means "the current default location", and
    /// ``resolve(_:)`` checks its logical library ID.
    func registerMobileDefaultPackage(at url: URL) throws -> LocalLibraryInstanceEntry {
        guard Self.canonicalPath(url) == Self.canonicalPath(KromoraStorage.defaultPortableLibraryPackageURL),
            !Self.isSymbolicLink(at: url)
        else {
            throw LocalLibraryRegistryError.rootOutsideOwnedStorage(instanceID: UUID())
        }
        if let existing = try loadSnapshot().entries.first(where: { $0.kind == .mobileDefault }) {
            return existing
        }
        return try register(
            instanceID: UUID(), kind: .mobileDefault, at: url, bookmark: nil,
            displayName: "Library", expectedLogicalID: nil, provenance: nil)
    }

    /// Registers a user-chosen Mac package outside app-owned storage. The root identity
    /// (volume + file identifiers) is recorded so a later replacement at the same path is
    /// detected instead of silently adopted.
    func registerExternalPackage(
        at url: URL,
        bookmark: Data? = nil,
        instanceID: UUID = UUID(),
        displayName: String? = nil,
        expectedLogicalID: UUID? = nil,
        provenance: LocalLibraryInstanceProvenance? = nil
    ) throws -> LocalLibraryInstanceEntry {
        #if os(macOS)
            return try register(
                instanceID: instanceID, kind: .external, at: url, bookmark: bookmark,
                displayName: displayName, expectedLogicalID: expectedLogicalID,
                provenance: provenance)
        #else
            throw LocalLibraryRegistryError.externalInstancesUnsupported
        #endif
    }

    private func register(
        instanceID: UUID,
        kind: LocalLibraryInstanceEntry.Kind,
        at url: URL,
        bookmark: Data?,
        displayName: String?,
        expectedLogicalID: UUID?,
        provenance: LocalLibraryInstanceProvenance?
    ) throws -> LocalLibraryInstanceEntry {
        let logicalID = try Self.validatedLogicalID(
            at: url, instanceID: instanceID, expectedLogicalID: expectedLogicalID)
        let path = Self.canonicalPath(url)
        let identity = Self.rootIdentity(at: url)
        return try mutate { snapshot in
            if let existing = snapshot.entry(for: instanceID) {
                guard existing.logicalLibraryID == logicalID, existing.kind == kind,
                    Self.sameRoot(existing, path: path, identity: identity)
                else {
                    throw LocalLibraryRegistryError.instanceConflict(instanceID: instanceID)
                }
                // Idempotent retry (restart, interrupted registration): refresh the mutable
                // display/provenance fields only.
                var updated = existing
                if let displayName { updated.displayName = displayName }
                if let provenance { updated.provenance = provenance }
                snapshot.entries[snapshot.entries.firstIndex(of: existing)!] = updated
                return updated
            }
            if let conflict = snapshot.entries.first(where: {
                Self.sameRoot($0, path: path, identity: identity)
            }) {
                throw LocalLibraryRegistryError.duplicateRoot(instanceID: conflict.instanceID)
            }
            let entry = LocalLibraryInstanceEntry(
                instanceID: instanceID,
                logicalLibraryID: logicalID,
                kind: kind,
                displayName: displayName,
                relativeRootPath: kind == .appLocal
                    ? "Libraries/\(instanceID.uuidString.lowercased()).kromoralibrary" : nil,
                rootPath: kind == .external ? path : nil,
                rootBookmark: bookmark,
                volumeIdentifier: identity.volume,
                fileIdentifier: identity.file,
                provenance: provenance,
                registeredAt: Date())
            snapshot.entries.append(entry)
            return entry
        }
    }

    // MARK: - Resolution

    /// Resolves a registered instance to its current root. A missing app-local root and a
    /// root whose package no longer carries the registered logical ID fail closed; callers
    /// must never fall back to creating a fresh package at a registered instance's path.
    func resolve(_ instanceID: UUID) throws -> ResolvedLocalLibraryInstance {
        let snapshot = try loadSnapshot()
        guard let entry = snapshot.entry(for: instanceID) else {
            throw LocalLibraryRegistryError.unknownInstance(instanceID)
        }
        switch entry.kind {
        case .appLocal:
            let url = packageURL(forInstanceID: instanceID)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw LocalLibraryRegistryError.missingPackage(instanceID: instanceID)
            }
            // An owned root that is a symlink could point at provider-backed storage.
            guard !Self.isSymbolicLink(at: url) else {
                throw LocalLibraryRegistryError.rootOutsideOwnedStorage(instanceID: instanceID)
            }
            // A different logical library at this instance's path is a displaced root, not a
            // library to adopt. An unreadable package is left for the opener to report.
            if let package = try? PortableLibraryPackage.openForQuery(at: url) {
                guard package.manifest.libraryID == entry.logicalLibraryID else {
                    throw LocalLibraryRegistryError.displacedPackage(instanceID: instanceID)
                }
            }
            return ResolvedLocalLibraryInstance(entry: entry, url: url, access: nil)
        case .mobileDefault:
            let url = KromoraStorage.defaultPortableLibraryPackageURL
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw LocalLibraryRegistryError.missingPackage(instanceID: instanceID)
            }
            guard !Self.isSymbolicLink(at: url) else {
                throw LocalLibraryRegistryError.rootOutsideOwnedStorage(instanceID: instanceID)
            }
            // As for app-local roots, an unreadable package is left for the opener: a process
            // killed mid-commit can leave the manifest absent until journal recovery runs.
            if let package = try? PortableLibraryPackage.openForQuery(at: url) {
                guard package.manifest.libraryID == entry.logicalLibraryID else {
                    throw LocalLibraryRegistryError.displacedPackage(instanceID: instanceID)
                }
            }
            return ResolvedLocalLibraryInstance(entry: entry, url: url, access: nil)
        case .external:
            return try resolveExternal(entry)
        }
    }

    private func resolveExternal(
        _ entry: LocalLibraryInstanceEntry
    ) throws -> ResolvedLocalLibraryInstance {
        var candidates: [(url: URL, bookmark: Data?)] = []
        if let bookmark = entry.rootBookmark {
            var stale = false
            if let url = try? SecurityScopedBookmark.resolve(bookmark, isStale: &stale) {
                candidates.append((url: url.standardizedFileURL, bookmark: bookmark))
            }
        }
        if let rootPath = entry.rootPath {
            let url = URL(fileURLWithPath: rootPath, isDirectory: true)
            if !candidates.contains(where: { $0.url.path == url.path }) {
                candidates.append((url: url, bookmark: nil))
            }
        }
        for candidate in candidates {
            var isDirectory = ObjCBool(false)
            guard
                FileManager.default.fileExists(
                    atPath: candidate.url.path, isDirectory: &isDirectory),
                isDirectory.boolValue
            else { continue }
            let identity = Self.rootIdentity(at: candidate.url)
            if let expectedVolume = entry.volumeIdentifier, let expectedFile = entry.fileIdentifier,
                expectedVolume != identity.volume || expectedFile != identity.file
            {
                throw LocalLibraryRegistryError.displacedPackage(instanceID: entry.instanceID)
            }
            let access =
                candidate.bookmark != nil
                ? SecurityScopedResourceAccess.startAccessing(candidate.url) : nil
            var resolvedEntry = entry
            if entry.rootPath != Self.canonicalPath(candidate.url) {
                resolvedEntry = (try? adoptExternalRoot(candidate.url, for: entry, access: access)) ?? entry
            }
            return ResolvedLocalLibraryInstance(
                entry: resolvedEntry, url: candidate.url, access: access)
        }
        // The registered path is gone. A rename within the same parent folder keeps the file
        // identifier, so it can be found and re-adopted; anything else is missing, and the
        // caller must not create a replacement there.
        if let renamed = findRenamedExternalRoot(for: entry) {
            let access = SecurityScopedResourceAccess.startAccessing(renamed)
            let adopted = (try? adoptExternalRoot(renamed, for: entry, access: access)) ?? entry
            return ResolvedLocalLibraryInstance(entry: adopted, url: renamed, access: access)
        }
        throw LocalLibraryRegistryError.missingPackage(instanceID: entry.instanceID)
    }

    private func findRenamedExternalRoot(
        for entry: LocalLibraryInstanceEntry
    ) -> URL? {
        guard let rootPath = entry.rootPath,
            entry.volumeIdentifier != nil, entry.fileIdentifier != nil
        else { return nil }
        let parent = URL(fileURLWithPath: rootPath, isDirectory: true).deletingLastPathComponent()
        guard
            let children = try? FileManager.default.contentsOfDirectory(
                at: parent, includingPropertiesForKeys: nil)
        else { return nil }
        return children.first { child in
            var isDirectory = ObjCBool(false)
            guard FileManager.default.fileExists(atPath: child.path, isDirectory: &isDirectory),
                isDirectory.boolValue
            else { return false }
            let identity = Self.rootIdentity(at: child)
            return identity.volume == entry.volumeIdentifier
                && identity.file == entry.fileIdentifier
        }
    }

    /// Persists the current location of a renamed external root (fresh path and bookmark) so
    /// the next launch resolves directly. Failure to persist is not fatal to this resolution.
    private func adoptExternalRoot(
        _ url: URL, for entry: LocalLibraryInstanceEntry, access: SecurityScopedResourceAccess?
    ) throws -> LocalLibraryInstanceEntry {
        let freshBookmark = (try? SecurityScopedBookmark.create(for: url)) ?? entry.rootBookmark
        let path = Self.canonicalPath(url)
        let identity = Self.rootIdentity(at: url)
        return try mutate { snapshot in
            guard
                let index = snapshot.entries.firstIndex(where: { $0.instanceID == entry.instanceID }
                )
            else { throw LocalLibraryRegistryError.unknownInstance(entry.instanceID) }
            snapshot.entries[index].rootPath = path
            snapshot.entries[index].rootBookmark = freshBookmark
            snapshot.entries[index].volumeIdentifier = identity.volume
            snapshot.entries[index].fileIdentifier = identity.file
            return snapshot.entries[index]
        }
    }

    // MARK: - Active selection and labels

    /// The persisted active instance. Selection is a registry fact and changes only here;
    /// registering an instance never selects it implicitly.
    func setActiveInstance(_ instanceID: UUID) throws -> LocalLibraryInstanceEntry {
        try mutate { snapshot in
            guard let entry = snapshot.entry(for: instanceID) else {
                throw LocalLibraryRegistryError.unknownInstance(instanceID)
            }
            snapshot.activeInstanceID = instanceID
            return entry
        }
    }

    func activeEntry() throws -> LocalLibraryInstanceEntry {
        let snapshot = try loadSnapshot()
        guard let active = snapshot.activeInstanceID else {
            throw LocalLibraryRegistryError.noActiveInstance
        }
        guard let entry = snapshot.entry(for: active) else {
            throw LocalLibraryRegistryError.corruptRegistry("active instance is not registered")
        }
        return entry
    }

    func resolveActive() throws -> ResolvedLocalLibraryInstance {
        try resolve(activeEntry().instanceID)
    }

    func updateDisplayName(_ displayName: String?, forInstance instanceID: UUID) throws
        -> LocalLibraryInstanceEntry
    {
        try mutate { snapshot in
            guard let index = snapshot.entries.firstIndex(where: { $0.instanceID == instanceID })
            else { throw LocalLibraryRegistryError.unknownInstance(instanceID) }
            snapshot.entries[index].displayName = displayName
            return snapshot.entries[index]
        }
    }

    /// Removes an app-local instance and its rebuildable index. Callers must first switch away
    /// from an active instance so its package lease and coordinators have been released.
    func deleteAppLocalInstance(_ instanceID: UUID) throws {
        Self.diskLock.lock()
        defer { Self.diskLock.unlock() }
            var snapshot = try loadSnapshotWhileLocked()
            guard let entry = snapshot.entry(for: instanceID) else {
                throw LocalLibraryRegistryError.unknownInstance(instanceID)
            }
            guard entry.kind == .appLocal else {
                throw LocalLibraryRegistryError.rootOutsideOwnedStorage(instanceID: instanceID)
            }
            guard snapshot.activeInstanceID != instanceID else {
                throw LocalLibraryRegistryError.activeInstanceCannotDelete
            }
            let packageURL = packageURL(forInstanceID: instanceID)
            guard !Self.isSymbolicLink(at: packageURL) else {
                throw LocalLibraryRegistryError.rootOutsideOwnedStorage(instanceID: instanceID)
            }
            if FileManager.default.fileExists(atPath: packageURL.path) {
                try FileManager.default.removeItem(at: packageURL)
            }
            snapshot.entries.removeAll { $0.instanceID == instanceID }
            try save(snapshot)
            let indexURL = indexURL(forInstanceID: instanceID)
            try? FileManager.default.removeItem(at: indexURL.deletingLastPathComponent())
    }
}
