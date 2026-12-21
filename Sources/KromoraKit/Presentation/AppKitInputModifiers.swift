#if os(macOS)
    import AppKit
    import SwiftUI

    /// The Mac input boundary for keyboard modifiers.
    ///
    /// Shared gesture workflows (masking, retouch) take `EventModifiers` as an explicit argument and never
    /// read global keyboard state. Native input surfaces translate AppKit state here, once, at the point
    /// where the pointer sample is delivered. Only the four editing modifiers and the two lock keys are
    /// carried; device-dependent bits and the function key have no shared meaning.
    extension EventModifiers {
        init(_ flags: NSEvent.ModifierFlags) {
            var result: EventModifiers = []
            if flags.contains(.shift) { result.insert(.shift) }
            if flags.contains(.control) { result.insert(.control) }
            if flags.contains(.option) { result.insert(.option) }
            if flags.contains(.command) { result.insert(.command) }
            if flags.contains(.capsLock) { result.insert(.capsLock) }
            if flags.contains(.numericPad) { result.insert(.numericPad) }
            self = result
        }

        /// The modifiers held right now. Only native input surfaces read this, when delivering a sample.
        static var current: EventModifiers { EventModifiers(NSEvent.modifierFlags) }
    }
#endif
