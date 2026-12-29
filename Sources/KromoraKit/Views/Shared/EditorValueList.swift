import SwiftUI

/// A panel's values share the same bindings and dial as the stacked editor.
struct EditorValueList<Leading: View, Trailing: View>: View {
    let controls: [AdjustmentValue]
    @Binding var selection: String
    var density: AdjustmentDial.Density = .touch
    @ViewBuilder var leading: Leading
    @ViewBuilder var trailing: Trailing

    var body: some View {
        VStack(spacing: 0) {
            leading
            ForEach(controls) { control in
                if control.id == selectedID {
                    AdjustmentDial(control: control, density: density)
                        .disabled(!control.isEnabled)
                        .padding(.horizontal, 12)
                        .background(.primary.opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
                } else {
                    Button { selection = control.id } label: {
                        HStack {
                            // Holds the name's place; the visible name sits over it.
                            Text(control.title).hidden()
                            Spacer()
                            Text(control.readout)
                                .monospacedDigit()
                                .foregroundStyle(control.isChanged ? KromoraTheme.primaryAccent : .secondary)
                        }
                        .frame(minHeight: 48)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(control.title)
                    .accessibilityValue(control.readout)
                    .accessibilityAction(named: Text("Reset to neutral"), control.resetIfChanged)
                    .accessibilityIdentifier("editor-control-\(control.id)")
                    // Outside the button's label, so a double-tap on the name is not two presses.
                    .overlay(alignment: .leading) { name(of: control) }
                    .disabled(!control.isEnabled)
                }
            }
            trailing
        }
    }

    /// An unselected row's name: one tap still selects, two reset without selecting first.
    private func name(of control: AdjustmentValue) -> some View {
        Text(control.title)
            .foregroundStyle(control.isEnabled ? .primary : .tertiary)
            .frame(minWidth: 44, minHeight: 48, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture(count: 2, perform: control.resetIfChanged)
            .onTapGesture { selection = control.id }
            // The row is one VoiceOver element, which carries the name and the reset action.
            .accessibilityHidden(true)
    }

    private var selectedID: String? {
        Self.selectedID(in: controls.map(\.id), selection: selection)
    }

    static func selectedID(in ids: [String], selection: String) -> String? {
        ids.contains(selection) ? selection : ids.first
    }
}
