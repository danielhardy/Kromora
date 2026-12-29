import SwiftUI

extension View {
    /// The iPad pointer's highlight over a plain control. The Mac's controls need none.
    func pointerHighlight() -> some View {
        #if os(iOS)
            hoverEffect(.highlight)
        #else
            self
        #endif
    }
}
