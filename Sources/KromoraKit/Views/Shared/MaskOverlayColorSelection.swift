import SwiftUI

extension KromoraSettings {
    /// The mask overlay color as SwiftUI's color picker binds it. A color with no RGB value leaves
    /// the stored one alone.
    var maskOverlayColorSelection: Color {
        get { maskOverlayAppearance.color.color }
        set {
            if let value = MaskOverlayColor(newValue) { maskOverlayAppearance.color = value }
        }
    }
}
