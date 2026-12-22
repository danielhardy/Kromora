#if os(iOS)
    import SwiftUI

    /// The application scene shared by the iPhone and iPad launcher. The bundle declares a single
    /// scene, so one process has one window and one writable workspace.
    @MainActor
    public struct KromoraMobileScene: Scene {
        private let delegate: KromoraMobileAppDelegate

        public init(delegate: KromoraMobileAppDelegate) {
            self.delegate = delegate
        }

        public var body: some Scene {
            WindowGroup {
                MobileLibraryShellView(launch: delegate.launch)
            }
        }
    }

    /// The adaptive placeholder Library. `NavigationSplitView` presents the collection list beside
    /// the Library on a regular width and as a navigation stack on a compact one, so rotation and
    /// iPad window resizing only change placement. Nothing here is a feature: the detail says so, and
    /// the one action it offers is disabled with a stated reason.
    @MainActor
    struct MobileLibraryShellView: View {
        /// The process-wide composition root, held so the shell and the later Library share one owner.
        /// The shell never opens it (see ``KromoraMobileAppDelegate``).
        let launch: AppLaunch
        @State private var state = LibraryShellState()

        var body: some View {
            @Bindable var state = state
            NavigationSplitView(preferredCompactColumn: $state.compactColumn) {
                List(LibraryShellState.Collection.allCases, selection: $state.selection) {
                    collection in
                    NavigationLink(value: collection) {
                        Label(collection.title, systemImage: collection.symbol)
                    }
                }
                .navigationTitle("Library")
            } detail: {
                LibraryPlaceholderView(collection: state.selection ?? .allPhotos)
            }
        }
    }

    @MainActor
    private struct LibraryPlaceholderView: View {
        let collection: LibraryShellState.Collection

        var body: some View {
            ContentUnavailableView {
                Label(LibraryShellState.unavailableTitle, systemImage: collection.symbol)
            } description: {
                Text(LibraryShellState.unavailableDetail)
            }
            .navigationTitle(collection.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("Import", systemImage: "square.and.arrow.down") {}
                        .disabled(true)
                        .accessibilityHint(LibraryShellState.importUnavailableHint)
                }
            }
        }
    }
#endif
