import Foundation

/// Product-owned Application Support storage.
///
/// The first Kromora launch adopts the pre-rename Lumo directory when it exists. The migration
/// is intentionally conservative: it moves the complete directory only when the new location is
/// absent, and otherwise leaves both locations untouched so an interrupted upgrade cannot erase
/// user data.
enum KromoraStorage {
    static let productDirectoryName = "Kromora"
    private static let legacyDirectoryName = "Lumo"
    private static let migrationLock = NSLock()

    /// Names for user-visible destinations. These are deliberately outside Application Support:
    /// files produced by an explicit user action must be easy to find, copy, and back up.
    static let defaultExportDirectoryName = "Kromora Exports"
    static let defaultUserLookDirectoryName = "Kromora Looks"

    static func applicationSupportRoot(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return root(in: base, fileManager: fileManager)
    }

    /// The disposable device-local cache boundary. Individual cache owners choose a child
    /// directory, but none of them should independently invent an Application Support path.
    static func cachesRoot(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return base.appendingPathComponent(productDirectoryName, isDirectory: true)
    }

    /// Application Support location for new projections. This deliberately does not call
    /// `root(in:)`: opening a portable package must not migrate or otherwise touch a legacy
    /// folder-backed library as a side effect of creating its disposable index.
    static func projectionRoot(fileManager: FileManager = .default) -> URL {
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return base.appendingPathComponent(productDirectoryName, isDirectory: true)
    }

    static func cacheDirectory(
        named name: String, fileManager: FileManager = .default
    ) -> URL {
        cachesRoot(fileManager: fileManager).appendingPathComponent(name, isDirectory: true)
    }

    /// The local query/index projection. Unlike render and analysis caches it is kept in
    /// Application Support because it is useful across launches, but it is never package truth.
    static func indexURL(
        for libraryID: UUID, fileManager: FileManager = .default
    ) -> URL {
        indexURL(for: libraryID, in: projectionRoot(fileManager: fileManager))
    }

    /// The index location beneath an explicit projection root. Production passes
    /// ``projectionRoot(fileManager:)``; tests pass a directory inside their fixture root.
    static func indexURL(for libraryID: UUID, in root: URL) -> URL {
        root
            .appendingPathComponent("Indexes", isDirectory: true)
            .appendingPathComponent(libraryID.uuidString.lowercased(), isDirectory: true)
            .appendingPathComponent("LibraryIndex.store")
    }

    static func launchHintsURL(fileManager: FileManager = .default) -> URL {
        launchHintsURL(in: projectionRoot(fileManager: fileManager))
    }

    static func launchHintsURL(in root: URL) -> URL {
        root.appendingPathComponent("LaunchHints.json", isDirectory: false)
    }

    /// The registry file for device-local library instances (KRMA-1314). It lives beside the
    /// indexes in the projection root, never inside a package, so transferring a package copy
    /// cannot carry another device's instance identity or active selection with it.
    static func registryURL(in root: URL) -> URL {
        root.appendingPathComponent("LibraryRegistry.json", isDirectory: false)
    }

    /// The app-owned storage root for local instances. Every writable app-local package lives
    /// directly beneath it as `<instance-id>.kromoralibrary`; provider-backed locations are
    /// import/export sources only and are never opened as a writable instance.
    static func librariesRoot(in root: URL) -> URL {
        root.appendingPathComponent("Libraries", isDirectory: true)
    }

    static func libraryPackageURL(forInstanceID instanceID: UUID, in root: URL) -> URL {
        librariesRoot(in: root)
            .appendingPathComponent(
                "\(instanceID.uuidString.lowercased()).kromoralibrary", isDirectory: true)
    }

    /// The index label for one local instance. Two instances may retain the same logical
    /// library ID, so instance indexes must never be keyed by logical ID alone.
    static func indexURL(forInstanceID instanceID: UUID, in root: URL) -> URL {
        root
            .appendingPathComponent("Indexes", isDirectory: true)
            .appendingPathComponent(instanceID.uuidString.lowercased(), isDirectory: true)
            .appendingPathComponent("LibraryIndex.store")
    }

    static func picturesDirectory(fileManager: FileManager = .default) -> URL {
        fileManager.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? homeDirectory(fileManager: fileManager).appendingPathComponent(
                "Pictures", isDirectory: true
            )
    }

    /// The fallback home for the Pictures default. `homeDirectoryForCurrentUser` is macOS-only, so the
    /// other platforms use the process home, which is their container.
    private static func homeDirectory(fileManager: FileManager) -> URL {
        #if os(macOS)
        return fileManager.homeDirectoryForCurrentUser
        #else
        return URL(filePath: NSHomeDirectory(), directoryHint: .isDirectory)
        #endif
    }

    static func defaultExportDirectory(fileManager: FileManager = .default) -> URL {
        picturesDirectory(fileManager: fileManager)
            .appendingPathComponent(defaultExportDirectoryName, isDirectory: true)
    }

    static func defaultUserLookDirectory(fileManager: FileManager = .default) -> URL {
        picturesDirectory(fileManager: fileManager)
            .appendingPathComponent(defaultUserLookDirectoryName, isDirectory: true)
    }

    static func packageDerivedDirectory(
        named name: String, under packageURL: URL
    ) -> URL {
        packageURL.standardizedFileURL
            .appendingPathComponent("Derived", isDirectory: true)
            .appendingPathComponent(name, isDirectory: true)
    }

    static let portableLibraryPackageName = "Kromora Library.kromoralibrary"

    /// The one user-visible library package. Application Support remains the home for rebuildable
    /// projections and device-local caches; it is never a second library.
    static var defaultPortableLibraryPackageURL: URL {
        let pictures = picturesDirectory()
        return pictures.appendingPathComponent(portableLibraryPackageName, isDirectory: true)
    }

    static func root(in base: URL, fileManager: FileManager = .default) -> URL {
        let current = base.appendingPathComponent(productDirectoryName, isDirectory: true)
        let legacy = base.appendingPathComponent(legacyDirectoryName, isDirectory: true)

        migrationLock.lock()
        defer { migrationLock.unlock() }
        if fileManager.fileExists(atPath: legacy.path), !fileManager.fileExists(atPath: current.path) {
            try? fileManager.moveItem(at: legacy, to: current)
        }
        return current
    }
}
