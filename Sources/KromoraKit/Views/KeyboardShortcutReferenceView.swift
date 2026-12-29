import SwiftUI

/// The searchable shortcut list, on the Mac and on iPad.
struct KeyboardShortcutReferenceView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private let entries = KeyboardShortcutCatalog.offered

    private var filtered: [KeyboardShortcutSpec] {
        guard !query.isEmpty else { return entries }
        return entries.filter {
            $0.action.localizedCaseInsensitiveContains(query)
                || $0.keys.localizedCaseInsensitiveContains(query)
                || $0.area.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            TextField("Search shortcuts", text: $query)
                .textFieldStyle(.roundedBorder)
                .padding(14)
            List(filtered) { entry in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(entry.action)
                        Text(entry.area).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(entry.keys).font(.system(.body, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(14)
        }
        #if os(macOS)
            .frame(width: 460, height: 480)
        #endif
    }
}
