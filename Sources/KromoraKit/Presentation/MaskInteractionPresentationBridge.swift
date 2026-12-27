import SwiftUI

#if os(macOS)
    import AppKit
#elseif os(iOS)
    import UIKit
#endif

/// SwiftUI projection for the platform-neutral mask overlay color.
///
/// Gesture state and durable mask recipes stay in `MaskInteractionState`; only this bridge knows
/// how a SwiftUI `Color` is represented and edited by the color picker.
extension MaskInteractionState {
    var overlayColor: Color {
        get { overlayColorValue.color }
        set {
            guard let value = MaskOverlayColor(newValue) else { return }
            overlayColorValue = value
        }
    }
}

extension MaskOverlayColor {
    var color: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    init?(_ color: Color) {
        #if os(macOS)
            guard let value = NSColor(color).usingColorSpace(.sRGB) else { return nil }
            self.init(
                red: Double(value.redComponent), green: Double(value.greenComponent),
                blue: Double(value.blueComponent), alpha: Double(value.alphaComponent)
            )
        #elseif os(iOS)
            // Picker colors can be grayscale or wide gamut; recipes store sRGB, as on Mac.
            guard let sRGB = CGColorSpace(name: CGColorSpace.sRGB),
                let value = UIColor(color).cgColor.converted(
                    to: sRGB, intent: .defaultIntent, options: nil),
                let components = value.components, components.count >= 4
            else { return nil }
            self.init(
                red: Double(components[0]), green: Double(components[1]),
                blue: Double(components[2]), alpha: Double(components[3])
            )
        #endif
    }
}
