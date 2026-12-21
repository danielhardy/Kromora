import XCTest

@testable import KromoraKit

final class SecurityScopedBookmarkTests: TempDirectoryTestCase {
    private func makeFolder(named name: String = "Folder") throws -> URL {
        let folder = tempDirectory.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    func testBookmarkResolvesBackToTheSameLocationWithoutBeingStale() throws {
        let folder = try makeFolder()
        let data = try SecurityScopedBookmark.create(for: folder)

        var stale = true
        let resolved = try SecurityScopedBookmark.resolve(data, isStale: &stale)

        XCTAssertFalse(stale)
        XCTAssertEqual(resolved.resolvingSymlinksInPath(), folder.resolvingSymlinksInPath())
    }

    #if os(macOS)
    /// Libraries, export folders and Look folders already persist bookmarks in the security-scoped
    /// encoding. The seam must keep writing that encoding, so the original explicit option still
    /// resolves what it mints.
    func testMacBookmarkKeepsTheDurableSecurityScopedEncoding() throws {
        let folder = try makeFolder()
        let data = try SecurityScopedBookmark.create(for: folder)

        var stale = true
        let resolved = try URL(
            resolvingBookmarkData: data,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        )

        XCTAssertFalse(stale)
        XCTAssertEqual(resolved.resolvingSymlinksInPath(), folder.resolvingSymlinksInPath())
    }
    #endif

    func testCreatingABookmarkForAMissingLocationThrows() {
        let missing = tempDirectory.appendingPathComponent("Missing", isDirectory: true)

        XCTAssertThrowsError(try SecurityScopedBookmark.create(for: missing))
    }

    func testResolvingBytesThatAreNotABookmarkThrows() {
        var stale = false

        XCTAssertThrowsError(
            try SecurityScopedBookmark.resolve(Data("not a bookmark".utf8), isStale: &stale)
        )
    }
}
