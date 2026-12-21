import XCTest

@testable import KromoraKit

/// Mac defaults for user-visible destinations. Production keeps these exact locations; the
/// platform seam only changes how the fallback home is found.
final class KromoraStorageTests: XCTestCase {
    func testPicturesDirectoryIsTheUserPicturesFolder() throws {
        let pictures = try XCTUnwrap(
            FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
        )

        XCTAssertEqual(KromoraStorage.picturesDirectory(), pictures)
    }

    func testUserVisibleDefaultsAreNamedFoldersInsidePictures() {
        let pictures = KromoraStorage.picturesDirectory()

        XCTAssertEqual(
            KromoraStorage.defaultExportDirectory().deletingLastPathComponent(), pictures)
        XCTAssertEqual(
            KromoraStorage.defaultExportDirectory().lastPathComponent,
            KromoraStorage.defaultExportDirectoryName)
        XCTAssertEqual(
            KromoraStorage.defaultUserLookDirectory().deletingLastPathComponent(), pictures)
        XCTAssertEqual(
            KromoraStorage.defaultUserLookDirectory().lastPathComponent,
            KromoraStorage.defaultUserLookDirectoryName)
        XCTAssertEqual(
            KromoraStorage.defaultPortableLibraryPackageURL.deletingLastPathComponent(), pictures)
    }
}
