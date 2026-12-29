import SwiftUI

/// The router that menu commands call, published per scene so `KromoraCommands` can reach the
/// window's view model from outside the view hierarchy.
extension FocusedValues {
    @Entry var keyboardRouter: KeyboardCommandRouter?
    /// Editor state that decides menu enablement; published alongside the router.
    @Entry var keyboardContext: KeyboardContext?
    /// File/Edit command enablement and Undo/Redo titles for the focused window.
    @Entry var menuAvailability: MenuCommandAvailability?
    /// Why shortcuts are off, where the host has to say (iPad). Nil on the Mac.
    @Entry var keyboardSuspension: KeyboardSuspension?
}
