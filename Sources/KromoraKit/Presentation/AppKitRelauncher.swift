#if os(macOS)
    import AppKit

    /// Starts a second instance of this app, then quits this one.
    struct AppKitRelauncher: AppRelaunching {
        func relaunch() async throws {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.createsNewApplicationInstance = true
            _ = try await NSWorkspace.shared.openApplication(
                at: Bundle.main.bundleURL, configuration: configuration)
            NSApp.terminate(nil)
        }
    }

    extension ActiveLibraryChooser {
        /// The Settings > Library flow with the Mac sheet and relaunch services.
        convenience init(
            selection: ActiveLibrarySelection,
            fileDialog: any FileDialogProviding,
            releaseLibrary: @escaping @MainActor () async -> LibraryReleaseOutcome = { .released }
        ) {
            self.init(
                selection: selection, fileDialog: fileDialog, sheets: AppKitSheetPresenter(),
                relauncher: AppKitRelauncher(), releaseLibrary: releaseLibrary)
        }
    }
#endif
