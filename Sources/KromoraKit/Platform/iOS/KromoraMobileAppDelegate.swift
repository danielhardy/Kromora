#if os(iOS)
    import UIKit

    /// Owns the one composition root of an iPhone or iPad process. The launcher adapts this delegate
    /// into its `App`, so there is exactly one `AppLaunch` per process however many times SwiftUI
    /// rebuilds the scene or the window is resized.
    ///
    /// The delegate builds the launch but does not open a library itself: the Library shell calls
    /// `open()` when it mounts (P2-06), which resolves the package location and takes the writer
    /// lease behind the first window. Keeping the open in the scene means a rebuilt scene or a
    /// resized window can never start a second open — `open()` is idempotent per launch.
    @MainActor
    public final class KromoraMobileAppDelegate: NSObject, UIApplicationDelegate {
        let launch: AppLaunch

        public override init() {
            #if DEBUG
                if let uiTest = MobileUITestLaunch.current {
                    uiTest.prepareFirstRun()
                    self.launch = AppLaunch(instanceRegistry: uiTest.preparedRegistry())
                } else {
                    self.launch = AppLaunch()
                }
            #else
                self.launch = AppLaunch()
            #endif
            super.init()
        }
    }

    #if DEBUG
        /// The launch configuration of the UI workflow test: a throwaway library, so the test
        /// never writes to the app's own, and optionally one image standing in for the system
        /// Files picker's selection. Release builds do not contain it.
        struct MobileUITestLaunch {
            let libraryID: UUID
            let importJPEGs: [Data]
            let showsWelcome: Bool

            static let current = MobileUITestLaunch(arguments: ProcessInfo.processInfo.arguments)

            init?(arguments: [String]) {
                func value(after flag: String) -> String? {
                    guard let index = arguments.firstIndex(of: flag),
                        arguments.indices.contains(index + 1)
                    else { return nil }
                    return arguments[index + 1]
                }
                // A UUID, not a path: the argument cannot name an existing library.
                let requested = value(after: "-kromora-ui-test-library")
                guard let id = requested.flatMap(UUID.init(uuidString:)) else { return nil }
                libraryID = id
                showsWelcome = arguments.contains("-kromora-ui-test-welcome")
                importJPEGs = arguments.enumerated().compactMap { index, argument in
                    guard argument == "-kromora-ui-test-import-jpeg",
                        arguments.indices.contains(index + 1)
                    else { return nil }
                    return Data(base64Encoded: arguments[index + 1])
                }
            }

            /// UI tests start with the first-run screens already seen, except the one that tests
            /// them, which asks for a fresh install's flags.
            func prepareFirstRun() {
                let defaults = UserDefaults.standard
                defaults.set(!showsWelcome, forKey: FirstRunOnboarding.hasSeenWelcomeKey)
                defaults.set(!showsWelcome, forKey: FirstRunOnboarding.hasDismissedHoldTipKey)
            }

            /// A private registry whose active library is an ordinary app-local instance, so
            /// launch and relaunch take the same route and writer lease as a user's library.
            func preparedRegistry() -> LocalLibraryRegistry {
                let registry = LocalLibraryRegistry(
                    rootURL: FileManager.default.temporaryDirectory
                        .appendingPathComponent("ui-test-\(libraryID.uuidString)"))
                if (try? registry.activeEntry()) == nil {
                    do {
                        _ = try registry.createInstance(instanceID: libraryID)
                        _ = try registry.setActiveInstance(libraryID)
                    } catch {
                        // Falling through would let the test write into the app's own library.
                        fatalError("UI test library setup failed: \(error)")
                    }
                }
                return registry
            }
        }
    #endif
#endif
