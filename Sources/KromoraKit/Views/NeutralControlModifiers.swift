import SwiftUI

extension View {
    /// Bordered style for ordinary one-shot actions. The window-wide copper tint is reserved for
    /// what is on or selected, so actions reset the inherited tint and read as plain buttons.
    /// Stateful controls use `.buttonStyle(.bordered)` with an explicit state-driven `.tint`.
    func neutralActionButton() -> some View {
        buttonStyle(.bordered).tint(nil)
    }

    /// Resets the inherited copper tint on a `Menu` or `.menu`-style `Picker`. Choosing from a
    /// menu is a passive choice, not an on/selected state, so it reads as an ordinary macOS control.
    func neutralMenu() -> some View {
        tint(nil)
    }

    /// The facet-toggle treatment: a checkbox where the platform offers one, a switch where
    /// it does not. The checkbox style is unavailable on iOS, so the shared facet sidebar
    /// takes this instead of naming a style directly.
    func facetToggleStyle() -> some View {
        #if os(macOS)
            toggleStyle(.checkbox)
        #else
            toggleStyle(.switch)
        #endif
    }
}
