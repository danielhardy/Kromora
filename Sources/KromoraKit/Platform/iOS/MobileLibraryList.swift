#if os(iOS)
    import Foundation
    import Observation

    /// The local libraries as the title menu lists them, read from the registry on demand.
    @MainActor
    @Observable
    final class MobileLibraryList {
        private(set) var entries: [LocalLibraryInstanceEntry] = []
        private(set) var activeID: UUID?

        var activeName: String {
            entries.first { $0.instanceID == activeID }.map(Self.name(of:)) ?? "Library"
        }

        static func name(of entry: LocalLibraryInstanceEntry) -> String {
            entry.displayName ?? "Library"
        }

        /// A registry that cannot be read leaves the list as it was; Manage Libraries reports why.
        func load(from registry: LocalLibraryRegistry) {
            guard let snapshot = try? registry.loadSnapshot() else { return }
            entries = snapshot.entries
            activeID = snapshot.activeInstanceID
        }
    }
#endif
