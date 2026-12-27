import Foundation
import XCTest

@testable import KromoraKit

/// KRMA-1314: local instance identity, registry persistence, and instance-routed opening.
/// Instances retain the logical library ID from their package manifest while the registry
/// (kept outside every package) owns instance identity, roots, and active selection.
@MainActor
final class LocalLibraryRegistryTests: TempDirectoryTestCase {
    private var registryRoot: URL {
        tempDirectory.appendingPathComponent("projections", isDirectory: true)
    }

    private func makeRegistry() -> LocalLibraryRegistry {
        LocalLibraryRegistry(rootURL: registryRoot)
    }

    private func makePackage(at url: URL, logicalID: UUID) throws -> PortableLibraryPackage {
        var manifest = PortablePackageManifest()
        manifest.libraryID = logicalID
        return try PortableLibraryPackage.create(at: url, manifest: manifest)
    }

    private func registryError(_ body: () throws -> Void) -> LocalLibraryRegistryError? {
        do {
            try body()
            return nil
        } catch let error as LocalLibraryRegistryError {
            return error
        } catch {
            XCTFail("Expected a registry error, got \(error)")
            return nil
        }
    }

    func testCreateInstancePersistsRegistryOutsidePackageAndRetainsLogicalID() throws {
        let registry = makeRegistry()
        let logicalID = UUID()
        let entry = try registry.createInstance(
            logicalLibraryID: logicalID, displayName: "Travel")

        XCTAssertEqual(entry.logicalLibraryID, logicalID)
        XCTAssertEqual(entry.kind, .appLocal)
        let packageURL = registry.packageURL(forInstanceID: entry.instanceID)
        XCTAssertEqual(packageURL, try registry.resolve(entry.instanceID).url)
        XCTAssertTrue(
            packageURL.path.hasPrefix(registry.librariesRootURL.standardizedFileURL.path + "/"))
        XCTAssertEqual(
            try PortableLibraryPackage.open(at: packageURL).manifest.libraryID, logicalID)

        // The registry is a sibling record under the projection root, never package data.
        XCTAssertTrue(FileManager.default.fileExists(atPath: registry.registryURL.path))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: packageURL.appendingPathComponent("LibraryRegistry.json").path))
        let restarted = try makeRegistry().loadSnapshot()
        XCTAssertEqual(restarted.entries, [entry])
        XCTAssertEqual(restarted.installationID, try registry.loadSnapshot().installationID)
        // Registration alone never selects.
        XCTAssertNil(restarted.activeInstanceID)
    }

    func testFirstReadPersistsStableInstallationID() throws {
        let registry = makeRegistry()
        XCTAssertFalse(FileManager.default.fileExists(atPath: registry.registryURL.path))

        let first = try registry.loadSnapshot()
        let second = try makeRegistry().loadSnapshot()

        XCTAssertEqual(first.installationID, second.installationID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: registry.registryURL.path))
    }

    func testActiveSelectionPersistsAcrossRegistryInstances() throws {
        let registry = makeRegistry()
        let first = try registry.createInstance()
        let second = try registry.createInstance()
        _ = try registry.setActiveInstance(second.instanceID)

        let restarted = makeRegistry()
        XCTAssertEqual(try restarted.activeEntry().instanceID, second.instanceID)
        XCTAssertEqual(
            try restarted.resolveActive().url,
            restarted.packageURL(forInstanceID: second.instanceID))
        XCTAssertNotEqual(first.instanceID, second.instanceID)
        let unknown = UUID()
        XCTAssertEqual(
            registryError { _ = try registry.setActiveInstance(unknown) },
            .unknownInstance(unknown))
        XCTAssertEqual(try restarted.activeEntry().instanceID, second.instanceID)
    }

    // Simulator only: these replace the package at the real default location.
    #if os(iOS) && targetEnvironment(simulator)
    func testMobileDefaultEntrySurvivesContainerRelocation() throws {
        let packageURL = KromoraStorage.defaultPortableLibraryPackageURL
        try? FileManager.default.removeItem(at: packageURL)
        defer { try? FileManager.default.removeItem(at: packageURL) }
        _ = try PortableLibraryPackage.create(at: packageURL)
        let registry = makeRegistry()
        let entry = try registry.registerMobileDefaultPackage(at: packageURL)
        XCTAssertNil(entry.rootPath, "An absolute container path must not be persisted.")

        // An entry written with a path from the container's previous location still resolves.
        var snapshot = try registry.loadSnapshot()
        snapshot.entries[0].rootPath = "/previous-container/Documents/Kromora Library.kromoralibrary"
        snapshot.entries[0].volumeIdentifier = "previous-volume"
        snapshot.entries[0].fileIdentifier = "previous-file"
        try JSONEncoder().encode(snapshot).write(to: registry.registryURL, options: .atomic)

        XCTAssertEqual(
            try registry.registerMobileDefaultPackage(at: packageURL).instanceID, entry.instanceID)
        XCTAssertEqual(try registry.resolve(entry.instanceID).url, packageURL)

        // A manifest left absent by a kill mid-commit is the opener's to recover.
        try FileManager.default.removeItem(at: packageURL.appendingPathComponent("manifest.json"))
        XCTAssertEqual(try registry.resolve(entry.instanceID).url, packageURL)
    }

    func testMobileLaunchMigratesLegacyDefaultLeaseAndOpensActiveRegistryInstance() async throws {
        let packageURL = KromoraStorage.defaultPortableLibraryPackageURL
        try? FileManager.default.removeItem(at: packageURL)
        defer { try? FileManager.default.removeItem(at: packageURL) }
        _ = try PortableLibraryPackage.create(at: packageURL)
        let sentinelURL = packageURL.appendingPathComponent("State/sentinel.txt")
        try FileManager.default.createDirectory(
            at: sentinelURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("preserved".utf8).write(to: sentinelURL)

        let registry = makeRegistry()
        let active = try registry.registerMobileDefaultPackage(at: packageURL)
        _ = try registry.setActiveInstance(active.instanceID)
        let previousWriter = try PortablePackageLease.acquire(
            at: packageURL, ownerID: UUID(), now: Date(), duration: 180)

        let defaults = UserDefaults(suiteName: "MobileLaunch-\(UUID().uuidString)")!
        let launch = AppLaunch(
            settings: KromoraSettings(preferences: defaults), instanceRegistry: registry)
        let model = launch.open()
        await launch.waitForLibraryOpen()

        XCTAssertEqual(model.libraryOpen.state, .ready)
        XCTAssertEqual(model.portableLibrary?.instanceID, active.instanceID)
        XCTAssertEqual(try registry.loadSnapshot().activeInstanceID, active.instanceID)
        XCTAssertEqual(try String(contentsOf: sentinelURL, encoding: .utf8), "preserved")
        let witness = try PackageJSONCoder.decode(
            PortablePackageSessionWitness.self,
            from: Data(contentsOf: packageURL.appendingPathComponent("manifest.lock")))
        XCTAssertEqual(witness.instanceID, active.instanceID)
        await model.shutdown()
        withExtendedLifetime(previousWriter) {}
    }
    #endif

    func testDeleteAppLocalInstanceRemovesPackageAndProjectionButProtectsActiveInstance() throws {
        let registry = makeRegistry()
        let active = try registry.createInstance(displayName: "Active")
        let inactive = try registry.createInstance(displayName: "Archive")
        _ = try registry.setActiveInstance(active.instanceID)

        XCTAssertEqual(
            registryError { try registry.deleteAppLocalInstance(active.instanceID) },
            .activeInstanceCannotDelete)
        try registry.deleteAppLocalInstance(inactive.instanceID)

        XCTAssertFalse(FileManager.default.fileExists(atPath: registry.packageURL(forInstanceID: inactive.instanceID).path))
        XCTAssertNil(try registry.loadSnapshot().entry(for: inactive.instanceID))
        XCTAssertEqual(try registry.activeEntry().instanceID, active.instanceID)
    }

    func testSameLogicalIDInstancesHaveIsolatedRootsIndexesAndContents() async throws {
        let registry = makeRegistry()
        let logicalID = UUID()
        let first = try registry.createInstance(logicalLibraryID: logicalID)
        let second = try registry.createInstance(logicalLibraryID: logicalID)
        XCTAssertNotEqual(first.instanceID, second.instanceID)
        XCTAssertNotEqual(
            registry.packageURL(forInstanceID: first.instanceID),
            registry.packageURL(forInstanceID: second.instanceID))
        XCTAssertNotEqual(
            registry.indexURL(forInstanceID: first.instanceID),
            registry.indexURL(forInstanceID: second.instanceID))

        let source = try Fixtures.writeJPEG(
            width: 16, height: 12, orientation: 1, named: "instance-a.jpg", in: tempDirectory)
        let sessionA = try PortableLibrarySession(instanceID: first.instanceID, registry: registry)
        XCTAssertEqual(sessionA.instanceID, first.instanceID)
        XCTAssertEqual(
            sessionA.indexURL, registry.indexURL(forInstanceID: first.instanceID))
        _ = try sessionA.importURLs([source], duplicatePolicy: .importAnyway)
        XCTAssertEqual(try sessionA.browsingAssets().count, 1)
        await sessionA.shutdown()

        let sessionB = try PortableLibrarySession(instanceID: second.instanceID, registry: registry)
        XCTAssertEqual(try sessionB.browsingAssets().count, 0)
        await sessionB.shutdown()

        // The legacy logical-ID index was never used for instance sessions.
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: registry.legacyIndexURL(forLogicalID: logicalID).path))
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: registry.indexURL(forInstanceID: first.instanceID).path))
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: registry.indexURL(forInstanceID: second.instanceID).path))

        let reopenedA = try PortableLibrarySession(instanceID: first.instanceID, registry: registry)
        XCTAssertEqual(try reopenedA.browsingAssets().count, 1)
        await reopenedA.shutdown()
    }

    func testRegistrationAfterValidationRejectsInvalidCorruptAndMismatchedPackages() throws {
        let registry = makeRegistry()
        let good = try registry.createInstance()
        _ = try registry.setActiveInstance(good.instanceID)
        let before = try registry.loadSnapshot()

        // A plain folder is not a package.
        let emptyID = UUID()
        let emptyURL = registry.packageURL(forInstanceID: emptyID)
        try FileManager.default.createDirectory(at: emptyURL, withIntermediateDirectories: true)
        let emptyError = registryError {
            _ = try registry.registerAppLocalPackage(at: emptyURL, instanceID: emptyID)
        }
        guard case .invalidPackage = emptyError else {
            return XCTFail(
                "empty folder registered instead of failing validation: \(String(describing: emptyError))"
            )
        }

        // A package with a corrupted membership shard fails full structural validation.
        let corruptID = UUID()
        let corruptURL = registry.packageURL(forInstanceID: corruptID)
        _ = try makePackage(at: corruptURL, logicalID: UUID())
        try Data("not json".utf8).write(
            to: corruptURL.appendingPathComponent("Catalog/Membership/00.json"))
        let corruptError = registryError {
            _ = try registry.registerAppLocalPackage(at: corruptURL, instanceID: corruptID)
        }
        guard case .invalidPackage = corruptError else {
            return XCTFail("corrupt package registered: \(String(describing: corruptError))")
        }

        // A valid package with an unexpected logical ID is not adopted under the wrong identity.
        let mismatchID = UUID()
        let expected = UUID()
        let actual = UUID()
        _ = try makePackage(at: registry.packageURL(forInstanceID: mismatchID), logicalID: actual)
        XCTAssertEqual(
            registryError {
                _ = try registry.registerAppLocalPackage(
                    at: registry.packageURL(forInstanceID: mismatchID), instanceID: mismatchID,
                    expectedLogicalID: expected)
            },
            .logicalIDMismatch(instanceID: mismatchID, expected: expected, actual: actual))

        // No failed attempt registered anything or disturbed the active selection.
        let after = try registry.loadSnapshot()
        XCTAssertEqual(after.entries, before.entries)
        XCTAssertEqual(after.activeInstanceID, good.instanceID)
        XCTAssertEqual(after.installationID, before.installationID)
    }

    func testMissingRegisteredPackageFailsClosedWithoutCreatingReplacement() async throws {
        let registry = makeRegistry()
        let entry = try registry.createInstance()
        let packageURL = registry.packageURL(forInstanceID: entry.instanceID)
        try FileManager.default.removeItem(at: packageURL)

        XCTAssertEqual(
            registryError { _ = try registry.resolve(entry.instanceID) },
            .missingPackage(instanceID: entry.instanceID))
        // Neither the opener nor the session may resurrect a registered instance's path.
        do {
            _ = try await PortablePackageOpener().open(
                instanceID: entry.instanceID, in: registry, allowsExpiredLeaseTakeover: false)
            XCTFail("missing instance opened")
        } catch let error as LocalLibraryRegistryError {
            XCTAssertEqual(error, .missingPackage(instanceID: entry.instanceID))
        }
        XCTAssertThrowsError(
            try PortableLibrarySession(instanceID: entry.instanceID, registry: registry)
        ) { error in
            XCTAssertEqual(
                error as? LocalLibraryRegistryError, .missingPackage(instanceID: entry.instanceID))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: packageURL.path))
        // The registration itself survives: restoring the package makes it resolvable again.
        XCTAssertEqual(try registry.loadSnapshot().entries, [entry])
    }

    func testDisplacedPackageAtRegisteredRootIsRefused() async throws {
        let registry = makeRegistry()
        let entry = try registry.createInstance()
        let packageURL = registry.packageURL(forInstanceID: entry.instanceID)
        try FileManager.default.removeItem(at: packageURL)
        _ = try makePackage(at: packageURL, logicalID: UUID())

        XCTAssertEqual(
            registryError { _ = try registry.resolve(entry.instanceID) },
            .displacedPackage(instanceID: entry.instanceID))
        do {
            _ = try await PortablePackageOpener().open(
                instanceID: entry.instanceID, in: registry, allowsExpiredLeaseTakeover: false)
            XCTFail("displaced package opened as the registered instance")
        } catch let error as LocalLibraryRegistryError {
            XCTAssertEqual(error, .displacedPackage(instanceID: entry.instanceID))
        }
        // The replacement is a readable package; only the instance claim was refused.
        XCTAssertNotEqual(
            try PortableLibraryPackage.open(at: packageURL).manifest.libraryID,
            entry.logicalLibraryID)
    }

    func testAppLocalRegistrationRejectsPathOutsideOwnedStorage() throws {
        let registry = makeRegistry()
        let providerURL =
            tempDirectory
            .appendingPathComponent("provider", isDirectory: true)
            .appendingPathComponent("Staged.kromoralibrary", isDirectory: true)
        _ = try makePackage(at: providerURL, logicalID: UUID())
        let instanceID = UUID()

        XCTAssertEqual(
            registryError {
                _ = try registry.registerAppLocalPackage(at: providerURL, instanceID: instanceID)
            },
            .rootOutsideOwnedStorage(instanceID: instanceID))
        XCTAssertTrue(try registry.loadSnapshot().entries.isEmpty)
    }

    func testAppLocalRegistrationRejectsOwnedPathThatIsSymlinkToProviderPackage() throws {
        let registry = makeRegistry()
        let instanceID = UUID()
        let providerURL = tempDirectory.appendingPathComponent(
            "Provider.kromoralibrary", isDirectory: true)
        _ = try makePackage(at: providerURL, logicalID: UUID())
        let ownedURL = registry.packageURL(forInstanceID: instanceID)
        try FileManager.default.createDirectory(
            at: ownedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: ownedURL, withDestinationURL: providerURL)

        XCTAssertEqual(
            registryError {
                _ = try registry.registerAppLocalPackage(at: ownedURL, instanceID: instanceID)
            },
            .rootOutsideOwnedStorage(instanceID: instanceID))
        XCTAssertTrue(try registry.loadSnapshot().entries.isEmpty)
    }

    func testResolveRejectsAppLocalRootReplacedBySymlink() throws {
        let registry = makeRegistry()
        let entry = try registry.createInstance()
        let ownedURL = registry.packageURL(forInstanceID: entry.instanceID)
        let providerURL = tempDirectory.appendingPathComponent(
            "Moved.kromoralibrary", isDirectory: true)
        try FileManager.default.moveItem(at: ownedURL, to: providerURL)
        try FileManager.default.createSymbolicLink(at: ownedURL, withDestinationURL: providerURL)

        XCTAssertEqual(
            registryError { _ = try registry.resolve(entry.instanceID) },
            .rootOutsideOwnedStorage(instanceID: entry.instanceID))
    }

    func testReregistrationIsIdempotentAndDuplicateRootIsRefused() throws {
        let registry = makeRegistry()
        let entry = try registry.createInstance()
        let again = try registry.registerAppLocalPackage(
            at: registry.packageURL(forInstanceID: entry.instanceID), instanceID: entry.instanceID)
        XCTAssertEqual(again, entry)
        XCTAssertEqual(try registry.loadSnapshot().entries, [entry])

        #if os(macOS)
            XCTAssertEqual(
                registryError {
                    _ = try registry.registerExternalPackage(
                        at: registry.packageURL(forInstanceID: entry.instanceID))
                },
                .duplicateRoot(instanceID: entry.instanceID))
        #endif
    }

    func testCreateInstanceRefusesExistingInstancePathWithoutOverwriting() throws {
        let registry = makeRegistry()
        let instanceID = UUID()
        let logicalID = UUID()
        _ = try registry.createInstance(instanceID: instanceID, logicalLibraryID: logicalID)

        XCTAssertEqual(
            registryError {
                _ = try registry.createInstance(instanceID: instanceID, logicalLibraryID: UUID())
            },
            .instanceConflict(instanceID: instanceID))
        XCTAssertEqual(
            try PortableLibraryPackage.open(
                at: registry.packageURL(forInstanceID: instanceID)
            ).manifest.libraryID,
            logicalID)
    }

    func testLegacyLogicalIndexSeedsInstanceIndexWithoutDeletingLegacy() async throws {
        let registry = makeRegistry()
        let logicalID = UUID()
        let instanceID = UUID()
        let packageURL = registry.packageURL(forInstanceID: instanceID)
        let package = try makePackage(at: packageURL, logicalID: logicalID)
        _ = try registry.registerAppLocalPackage(at: packageURL, instanceID: instanceID)

        let legacyURL = registry.legacyIndexURL(forLogicalID: logicalID)
        try LibraryIndexProjection(package: package).write(to: legacyURL)
        let legacyBytes = try Data(contentsOf: legacyURL)

        let session = try PortableLibrarySession(instanceID: instanceID, registry: registry)
        XCTAssertEqual(session.indexURL, registry.indexURL(forInstanceID: instanceID))
        let instanceIndex = try LibraryIndexProjection.load(from: session.indexURL)
        XCTAssertEqual(instanceIndex.libraryID, logicalID)
        await session.shutdown()

        XCTAssertEqual(try Data(contentsOf: legacyURL), legacyBytes)
    }

    func testInstanceSessionRebuildsIndexWrittenForAnotherLogicalID() async throws {
        let registry = makeRegistry()
        let entry = try registry.createInstance()
        let session = try PortableLibrarySession(instanceID: entry.instanceID, registry: registry)
        await session.shutdown()

        let wrong = try LibraryIndexProjection(libraryID: UUID(), entries: [])
        try wrong.write(to: registry.indexURL(forInstanceID: entry.instanceID))

        let reopened = try PortableLibrarySession(instanceID: entry.instanceID, registry: registry)
        XCTAssertTrue(reopened.didRepairIndexOnOpen)
        let repaired = try LibraryIndexProjection.load(
            from: registry.indexURL(forInstanceID: entry.instanceID))
        XCTAssertEqual(repaired.libraryID, entry.logicalLibraryID)
        await reopened.shutdown()
    }

    func testPackageOpenerOpensByInstanceIDAndStampsTheInstance() async throws {
        let registry = makeRegistry()
        let entry = try registry.createInstance()
        let opened = try await PortablePackageOpener().open(
            instanceID: entry.instanceID, in: registry, allowsExpiredLeaseTakeover: false)
        XCTAssertEqual(opened.instanceID, entry.instanceID)
        XCTAssertEqual(opened.package.manifest.libraryID, entry.logicalLibraryID)
        opened.releaseUnbound()

        // Binding through the session keeps the instance-routed index.
        let session = try PortableLibrarySession(
            opened: try await PortablePackageOpener().open(
                instanceID: entry.instanceID, in: registry, allowsExpiredLeaseTakeover: false),
            projectionRoot: registry.rootURL)
        XCTAssertEqual(session.instanceID, entry.instanceID)
        XCTAssertEqual(session.indexURL, registry.indexURL(forInstanceID: entry.instanceID))
        await session.shutdown()
    }

    #if os(macOS)
        func testExternalPackageReplacementAtSamePathIsDetectedAsDisplaced() throws {
            let registry = makeRegistry()
            let url = tempDirectory.appendingPathComponent(
                "External.kromoralibrary", isDirectory: true)
            let entry = try registry.registerExternalPackage(
                at: url,
                bookmark: try SecurityScopedBookmark.create(for: makeExternalPackage(at: url)))
            try FileManager.default.removeItem(at: url)
            XCTAssertEqual(
                registryError { _ = try registry.resolve(entry.instanceID) },
                .missingPackage(instanceID: entry.instanceID))

            _ = try makePackage(at: url, logicalID: UUID())
            XCTAssertEqual(
                registryError { _ = try registry.resolve(entry.instanceID) },
                .displacedPackage(instanceID: entry.instanceID))
        }

        func testExternalPackageRenamedWithinParentIsReadopted() throws {
            let registry = makeRegistry()
            let url = tempDirectory.appendingPathComponent(
                "External.kromoralibrary", isDirectory: true)
            let entry = try registry.registerExternalPackage(
                at: url,
                bookmark: try SecurityScopedBookmark.create(for: makeExternalPackage(at: url)))
            let renamed = tempDirectory.appendingPathComponent(
                "Renamed.kromoralibrary", isDirectory: true)
            try FileManager.default.moveItem(at: url, to: renamed)

            let resolved = try registry.resolve(entry.instanceID)
            XCTAssertEqual(
                resolved.url.resolvingSymlinksInPath().path,
                renamed.resolvingSymlinksInPath().path)
            XCTAssertEqual(resolved.logicalLibraryID, entry.logicalLibraryID)
            XCTAssertEqual(
                try registry.loadSnapshot().entry(for: entry.instanceID)?.rootPath,
                renamed.resolvingSymlinksInPath().path)
        }

        private func makeExternalPackage(at url: URL) throws -> URL {
            _ = try makePackage(at: url, logicalID: UUID())
            return url
        }
    #endif
}
