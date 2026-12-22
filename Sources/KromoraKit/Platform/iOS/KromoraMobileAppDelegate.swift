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
            self.launch = AppLaunch()
            super.init()
        }
    }
#endif
