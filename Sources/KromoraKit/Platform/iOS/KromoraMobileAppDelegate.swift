#if os(iOS)
    import UIKit

    /// Owns the one composition root of an iPhone or iPad process. The launcher adapts this delegate
    /// into its `App`, so there is exactly one `AppLaunch` per process however many times SwiftUI
    /// rebuilds the scene or the window is resized.
    ///
    /// The delegate builds the launch but does not open a library. Opening resolves a package location
    /// and takes the writer lease, and the iOS container storage, writer-ownership and suspension
    /// policy that must govern that arrive with the Library (P2). Until then the shell mounts on the
    /// launch and nothing can write.
    @MainActor
    public final class KromoraMobileAppDelegate: NSObject, UIApplicationDelegate {
        let launch: AppLaunch

        public override init() {
            self.launch = AppLaunch()
            super.init()
        }
    }
#endif
