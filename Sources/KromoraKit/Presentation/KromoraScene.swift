#if os(macOS)
    import SwiftUI

    /// The application scenes shared by every Kromora launcher.
    @MainActor
    public struct KromoraScene: Scene {
        private let delegate: KromoraAppDelegate

        public init(delegate: KromoraAppDelegate) {
            self.delegate = delegate
        }

        public var body: some Scene {
            WindowGroup {
                KromoraRootView(launch: delegate.launch)
                    .frame(minWidth: 800, minHeight: 500)
            }
            .windowStyle(.titleBar)
            .defaultSize(width: 1200, height: 800)

            Window("About Kromora", id: KromoraAboutView.windowID) {
                KromoraAboutView()
                    // Fixed, so a previously saved window frame cannot change the size on reopen.
                    .frame(width: 532, height: 260)
            }
            .windowResizability(.contentSize)

            Window("Manage Libraries", id: LocalLibraryManagerView.windowID) {
                LocalLibraryManagerView(launch: delegate.launch)
                    .frame(minWidth: 620, minHeight: 520)
            }
            .commands {
                KromoraCommands(settings: delegate.launch.settings)
            }

            Settings {
                KromoraSettingsScene(launch: delegate.launch, delegate: delegate)
            }
        }
    }

    /// Deliberately not `private`: SwiftUI derives the window-frame autosave key from this type's
    /// name, and a private type's name embeds a per-build context address, so the saved frame would
    /// never be found again on the next launch.
    @MainActor
    struct KromoraRootView: View {
        let launch: AppLaunch

        var body: some View {
            if let viewModel = launch.viewModel {
                ContentView(viewModel: viewModel)
            } else {
                ProgressView()
                    .controlSize(.large)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .task { launch.open() }
            }
        }
    }

    @MainActor
    private struct KromoraSettingsScene: View {
        let launch: AppLaunch
        let delegate: KromoraAppDelegate
        @Environment(\.openWindow) private var openWindow
        @State private var editDatabaseURL: URL?

        var body: some View {
            KromoraSettingsView(
                settings: launch.settings,
                editDatabaseURL: editDatabaseURL,
                openWindow: { openWindow(id: LocalLibraryManagerView.windowID) },
                releaseLibrary: { await delegate.flushAndReleaseLibrary() }
            )
            .task {
                editDatabaseURL = await launch.open().editDatabaseURL
            }
        }
    }
#endif
