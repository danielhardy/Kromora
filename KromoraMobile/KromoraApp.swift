import KromoraKit
import SwiftUI

// The iPhone and iPad launcher. All behavior lives in KromoraKit; this file only names the delegate
// and the scene. The Mac app has its own launcher in Kromora/ (and Sources/Kromora/ for SwiftPM).
@main
struct KromoraApp: App {
    @UIApplicationDelegateAdaptor(KromoraMobileAppDelegate.self) private var appDelegate

    var body: some Scene {
        KromoraMobileScene(delegate: appDelegate)
    }
}
