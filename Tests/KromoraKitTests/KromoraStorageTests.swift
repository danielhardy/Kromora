import XCTest

@testable import KromoraKit

/// Per-platform defaults for user-visible destinations. Production keeps these exact locations.
final class KromoraStorageTests: XCTestCase {
    func testUserContentDirectoryIsPicturesOnMacAndDocumentsOnIOS() throws {
        #if os(macOS)
        let directory = FileManager.SearchPathDirectory.picturesDirectory
        #else
        // A device refuses to create a Pictures folder in the container, which the simulator allows.
        let directory = FileManager.SearchPathDirectory.documentDirectory
        #endif
        let expected = try XCTUnwrap(FileManager.default.urls(for: directory, in: .userDomainMask).first)

        XCTAssertEqual(
            KromoraStorage.userContentDirectory().standardizedFileURL, expected.standardizedFileURL)
    }

    func testUserVisibleDefaultsAreNamedFoldersInsideUserContent() {
        let content = KromoraStorage.userContentDirectory()

        XCTAssertEqual(
            KromoraStorage.defaultExportDirectory().deletingLastPathComponent(), content)
        XCTAssertEqual(
            KromoraStorage.defaultExportDirectory().lastPathComponent,
            KromoraStorage.defaultExportDirectoryName)
        XCTAssertEqual(
            KromoraStorage.defaultUserLookDirectory().deletingLastPathComponent(), content)
        XCTAssertEqual(
            KromoraStorage.defaultUserLookDirectory().lastPathComponent,
            KromoraStorage.defaultUserLookDirectoryName)
        XCTAssertEqual(
            KromoraStorage.defaultPortableLibraryPackageURL.deletingLastPathComponent(), content)
    }

    func testInstanceStorageRootsAreOwnedAndIndexKeyedByInstance() {
        let root = URL(fileURLWithPath: "/tmp/KromoraStorageTests", isDirectory: true)
        let instanceID = UUID(uuidString: "D90B0CF5-85E5-4E5E-AD66-3E3B44F9B8B0")!
        let logicalID = UUID(uuidString: "1D2C3B4A-5968-4712-8F9E-0A1B2C3D4E5F")!

        XCTAssertEqual(
            KromoraStorage.registryURL(in: root),
            root.appendingPathComponent("LibraryRegistry.json"))
        XCTAssertEqual(
            KromoraStorage.libraryPackageURL(forInstanceID: instanceID, in: root),
            root.appendingPathComponent("Libraries", isDirectory: true)
                .appendingPathComponent(
                    "d90b0cf5-85e5-4e5e-ad66-3e3b44f9b8b0.kromoralibrary", isDirectory: true))
        XCTAssertEqual(
            KromoraStorage.indexURL(forInstanceID: instanceID, in: root),
            root.appendingPathComponent("Indexes", isDirectory: true)
                .appendingPathComponent("d90b0cf5-85e5-4e5e-ad66-3e3b44f9b8b0", isDirectory: true)
                .appendingPathComponent("LibraryIndex.store"))
        XCTAssertNotEqual(
            KromoraStorage.indexURL(forInstanceID: instanceID, in: root),
            KromoraStorage.indexURL(for: logicalID, in: root))
    }
}
