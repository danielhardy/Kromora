import SwiftUI

/// The text tabs over a tool's controls, with the tool's buttons at the end.
struct EditorSubtabRow<Tab, Trailing: View>: View
where Tab: Hashable & CaseIterable & RawRepresentable, Tab.RawValue == String,
    Tab.AllCases: RandomAccessCollection {
    @Binding var selection: Tab
    /// Marks a tab whose values have been changed.
    var isHighlighted: (Tab) -> Bool = { _ in false }
    @ViewBuilder var trailing: Trailing

    var body: some View {
        HStack(spacing: 4) {
            // The tabs scroll at large text sizes, keeping the tool's buttons on screen.
            ViewThatFits(in: .horizontal) {
                tabs
                ScrollView(.horizontal) { tabs }
                    .scrollIndicators(.hidden)
            }
            Spacer(minLength: 0)
            trailing
        }
        .padding(.horizontal, 8)
    }

    private var tabs: some View {
        HStack(spacing: 4) {
            ForEach(Tab.allCases, id: \.self) { tab in
                let isSelected = selection == tab
                Button {
                    selection = tab
                } label: {
                    Text(tab.rawValue)
                        .font(.body.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(
                            isHighlighted(tab)
                                ? KromoraTheme.primaryAccent : isSelected ? Color.primary : .secondary)
                        .lineLimit(1)
                        // Narrow enough for three tabs and Reset in the 300 pt panel.
                        .padding(.horizontal, 7)
                        .frame(minWidth: 48, minHeight: 44)
                        .overlay(alignment: .bottom) {
                            if isSelected {
                                Rectangle().fill(KromoraTheme.primaryAccent).frame(height: 2)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityValue(isHighlighted(tab) ? "Changed" : "")
                .accessibilityIdentifier("editor-tab-\(tab.rawValue.lowercased())")
            }
        }
    }
}
