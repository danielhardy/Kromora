import SwiftUI

/// The visible label for an adjustment row.
///
/// A double-click is deliberately the only pointer gesture installed here. A single click remains
/// passive, while the named accessibility action gives VoiceOver users (and keyboard users through
/// the accessibility action menu) the same reset operation without relying on a mouse gesture.
struct ResettableAdjustmentLabel: View {
    let title: String
    let reset: () -> Void
    var resetActionTitle: String = "Reset to neutral"
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Text(title)
            .font(.caption)
            .foregroundStyle(isEnabled ? KromoraTheme.adjustmentLabel : Color.secondary)
            .modifier(
                ResetOnDoubleTap(title: title, reset: reset, resetActionTitle: resetActionTitle))
    }
}

/// The double-click or double-tap reset on an adjustment's name, with its VoiceOver action.
private struct ResetOnDoubleTap: ViewModifier {
    let title: String
    let reset: () -> Void
    var resetActionTitle = "Reset to neutral"

    #if os(macOS)
        private static let resetGesture = "Double-click"
    #else
        private static let resetGesture = "Double-tap"
    #endif

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .onTapGesture(count: 2, perform: reset)
            .accessibilityElement()
            .accessibilityLabel(title)
            .accessibilityHint("\(Self.resetGesture) to \(resetActionTitle.lowercased()).")
            .accessibilityAction(named: Text(resetActionTitle), reset)
    }
}

extension View {
    /// Makes a touch adjustment's visible name reset that one control on a double-tap. A single
    /// tap writes nothing.
    func resetsAdjustment(_ control: AdjustmentValue) -> some View {
        frame(minHeight: 44)
            .modifier(ResetOnDoubleTap(title: control.fullTitle, reset: control.resetIfChanged))
            .accessibilityIdentifier("editor-label-\(control.id)")
    }
}
