#if os(iOS)
    import SwiftUI
    import UIKit

    /// UIKit modifier state is translated once at the native input boundary.
    extension EventModifiers {
        init(_ flags: UIKeyModifierFlags) {
            var result: EventModifiers = []
            if flags.contains(.shift) { result.insert(.shift) }
            if flags.contains(.control) { result.insert(.control) }
            if flags.contains(.alternate) { result.insert(.option) }
            if flags.contains(.command) { result.insert(.command) }
            if flags.contains(.alphaShift) { result.insert(.capsLock) }
            if flags.contains(.numericPad) { result.insert(.numericPad) }
            self = result
        }
    }
#endif
