import Foundation

/// Creates and resolves the platform's persisted grant to a user-chosen location.
///
/// On macOS the sandbox needs a security-scoped bookmark so that a location chosen in a panel can be
/// reached in a later launch. Those bytes are the durable encoding that existing library, export,
/// Look and import records already store, so the macOS option set must not change. iOS and iPadOS do
/// not offer the security-scope option. Their document-picker URLs arrive already granted, and a
/// plain bookmark keeps the grant across launches once the URL is started through
/// ``SecurityScopedResourceAccess``.
///
/// Callers keep the bookmark bytes they persist. Only the option sets differ by platform, and this is
/// the only place in `KromoraKit` that names `.withSecurityScope`.
enum SecurityScopedBookmark {
    /// Mint a bookmark for `url`. Whether a failure is fatal is the caller's decision.
    static func create(for url: URL) throws -> Data {
        try url.bookmarkData(
            options: creationOptions,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
    }

    /// Resolve stored bookmark bytes. A stale result means the caller should mint a fresh bookmark
    /// once the resolved location has proved usable. Access is not started here.
    static func resolve(_ data: Data, isStale: inout Bool) throws -> URL {
        try URL(
            resolvingBookmarkData: data,
            options: resolutionOptions,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
    }

    private static var creationOptions: URL.BookmarkCreationOptions {
        #if os(macOS)
        return [.withSecurityScope]
        #else
        return []
        #endif
    }

    private static var resolutionOptions: URL.BookmarkResolutionOptions {
        #if os(macOS)
        return [.withSecurityScope]
        #else
        return []
        #endif
    }
}
