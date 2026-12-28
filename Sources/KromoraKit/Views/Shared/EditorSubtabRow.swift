import SwiftUI

/// The text tabs over a tool's controls, with the tool's buttons at the end.
struct EditorSubtabRow<Tab, Trailing: View>: View
where Tab: Hashable & CaseIterable & RawRepresentable, Tab.RawValue == String,
    Tab.AllCases: RandomAccessCollection {
    @Binding var selection: Tab
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 4) {
            ForEach(Tab.allCases, id: \.self) { tab in
                let isSelected = selection == tab
                Button {
                    selection = tab
                } label: {
                    Text(tab.rawValue)
                        .font(.body.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? Color.primary : .secondary)
                        .padding(.horizontal, 10)
                        .frame(minWidth: 56, minHeight: 44)
                        .overlay(alignment: .bottom) {
                            if isSelected {
                                Rectangle().fill(KromoraTheme.primaryAccent).frame(height: 2)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityIdentifier("editor-tab-\(tab.rawValue.lowercased())")
            }
            Spacer(minLength: 0)
            trailing
        }
        .padding(.horizontal, 8)
    }
}
