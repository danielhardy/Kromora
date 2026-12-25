import SwiftUI

/// The Auto action changes its symbol while its work is running. Both symbols share one toolbar
/// icon box, so the button footprint stays put. Callers provide the action and accessibility text
/// for the current lifecycle state.
struct AutoToolbarButton: View {
    let isInProgress: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: isInProgress ? "hourglass" : "wand.and.stars")
                .frame(width: 18, height: 16)
                .accessibilityHidden(true)
        }
    }
}
