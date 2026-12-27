import SwiftUI

/// Compact category picker for the value-only edit clipboard.
struct SelectiveCopySheet: View {
    @Binding var categories: Set<EditClipboardPayload.Category>
    let sourceName: String
    let onCopy: () -> Void
    let onCancel: () -> Void

    var body: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: 16) {
            header
            categoryToggles
            actions
        }
        .padding(22)
        .frame(width: 320)
        #else
        // A phone in landscape, or large Dynamic Type, is shorter than the list, so the list
        // scrolls and the actions stay below it.
        VStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header
                    categoryToggles
                }
                .padding(22)
            }
            .scrollBounceBehavior(.basedOnSize)
            actions
                .padding(.horizontal, 22)
                .padding(.vertical, 12)
        }
        .frame(maxWidth: 360)
        #endif
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Copy Edits")
                .font(.headline)
            Text("Choose which edits to copy from \(sourceName).")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }

    private var categoryToggles: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(EditClipboardPayload.Category.allCases, id: \.self) { category in
                Toggle(
                    category.title,
                    isOn: Binding(
                        get: { categories.contains(category) },
                        set: { isSelected in
                            if isSelected {
                                categories.insert(category)
                            } else {
                                categories.remove(category)
                            }
                        }
                    )
                )
            }
        }
    }

    private var actions: some View {
        HStack {
            Button("Cancel", action: onCancel)
                .neutralActionButton()
                .keyboardShortcut(.cancelAction)
            Spacer()
            Button("Copy", action: onCopy)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(categories.isEmpty)
        }
    }
}
