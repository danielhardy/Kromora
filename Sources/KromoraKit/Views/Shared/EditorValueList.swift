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
                            Text(control.title)
                            Spacer()
                            Text(control.readout)
                                .monospacedDigit()
                                .foregroundStyle(control.isChanged ? KromoraTheme.primaryAccent : .secondary)
                        }
                        .frame(minHeight: 48)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(control.readout)
                    .accessibilityIdentifier("editor-control-\(control.id)")
                    .disabled(!control.isEnabled)
                }
            }
            trailing
        }
    }

    private var selectedID: String? {
        Self.selectedID(in: controls.map(\.id), selection: selection)
    }

    static func selectedID(in ids: [String], selection: String) -> String? {
        ids.contains(selection) ? selection : ids.first
    }
}
