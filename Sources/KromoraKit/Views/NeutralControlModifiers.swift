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
}
