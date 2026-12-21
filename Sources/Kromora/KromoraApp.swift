import SwiftUI
import KromoraKit

// The AppKit delegate adaptor and this scene exist only on macOS. The iOS and iPadOS app has its own
// launcher in the Xcode project (P1-06) and depends on the same KromoraKit product.
#if os(macOS)
@main
struct KromoraApp: App {
    @NSApplicationDelegateAdaptor(KromoraAppDelegate.self) private var appDelegate

    var body: some Scene {
        KromoraScene(delegate: appDelegate)
    }
}
#endif
