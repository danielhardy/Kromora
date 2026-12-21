#if os(macOS)
import SwiftUI
import AppKit

/// Docked panel listing package-backed library images, grouped by package-relative path.
/// Click a row to open it; the current selection is highlighted and scrolled
/// into view, staying in sync with the filmstrip and ←/→ navigation.
struct SourceBrowserView: View {
    let viewModel: AppViewModel
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Bindable var collection: ImageCollection

    init(viewModel: AppViewModel) {
        self.viewModel = viewModel
        self._collection = Bindable(wrappedValue: viewModel.collection)
    }

    init(viewModel: AppViewModel, collection: ImageCollection) {
        self.viewModel = viewModel
        self._collection = Bindable(wrappedValue: collection)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            list
        }
        .background(KromoraTheme.secondaryChrome)
    }

    // MARK: - Header

    private var header: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "folder")
                    .foregroundColor(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Library")
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        Text(
                            collection.filter.isFiltered
                                ? "\(collection.filteredItemCount) of \(collection.items.count) images"
                                : "\(collection.items.count) image\(collection.items.count == 1 ? "" : "s")"
                        )
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button {
                    viewModel.refreshSource()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .foregroundColor(.secondary)
                .help("Rebuild library index")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            if let warning = collection.scanWarnings.last {
                Text(warning.message)
                    .font(.caption2)
                    .foregroundColor(.orange)
                    .lineLimit(2)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 6)
            }
        }
    }

    // MARK: - List

    private var list: some View {
        ScrollViewReader { proxy in
            List {
                ForEach(groups) { group in
                    if showHeaders {
                        Section {
                            rows(group)
                        } header: {
                            Text(group.name)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    } else {
                        rows(group)
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .onChange(of: collection.selectedIndex) { _, idx in
                guard collection.items.indices.contains(idx) else { return }
                withAnimation(
                    .easeInOut(duration: 0.2).respectingReduceMotion(accessibilityReduceMotion)
                ) {
                    proxy.scrollTo(collection.items[idx].id, anchor: .center)
                }
            }
        }
    }

    @ViewBuilder
    private func rows(_ group: Group) -> some View {
        ForEach(group.entries, id: \.item.id) { entry in
            Button {
                let modifiers = NSEvent.modifierFlags.intersection(.deviceIndependentFlagsMask)
                var selectionModifiers: LibrarySelectionModel.Modifiers = []
                if modifiers.contains(.command) { selectionModifiers.insert(.command) }
                if modifiers.contains(.shift) { selectionModifiers.insert(.shift) }
                viewModel.selectCollectionImage(
                    at: entry.index, modifiers: selectionModifiers
                )
            } label: {
                SourceBrowserRow(
                    item: entry.item,
                    isSelected: collection.selection.selectedIDs.contains(entry.item.id)
                )
            }
            .buttonStyle(.plain)
            .onAppear {
                collection.requestThumbnail(for: entry.item.id)
            }
            .onDisappear {
                collection.releaseThumbnail(for: entry.item.id)
            }
            .id(entry.item.id)
            .listRowBackground(
                entry.index == collection.selectedIndex
                    ? KromoraTheme.primaryAccent.opacity(0.22)
                    : Color.clear
            )
        }
    }

    // MARK: - Grouping

    /// Only show section headers when the package contains more than one relative group.
    private var showHeaders: Bool { groups.count > 1 }

    private struct Group: Identifiable {
        let id: String
        let name: String
        let entries: [(index: Int, item: ImageCollection.Item)]
    }

    /// Items grouped by subfolder, preserving each item's index in
    /// `collection.items` (which the filmstrip and navigation use). Items are
    /// already sorted by subfolder, so groups come out in order.
    private var groups: [Group] {
        var order: [String] = []
        var buckets: [String: [(Int, ImageCollection.Item)]] = [:]
        for i in collection.filteredIndices {
            let item = collection.items[i]
            if buckets[item.subfolder] == nil { order.append(item.subfolder) }
            buckets[item.subfolder, default: []].append((i, item))
        }
        return order.map { key in
            Group(
                id: key.isEmpty ? "·root" : key,
                name: key.isEmpty ? "Images" : key,
                entries: buckets[key]!.map { (index: $0.0, item: $0.1) }
            )
        }
    }
}

// MARK: - Row

private struct SourceBrowserRow: View {
    @Bindable var item: ImageCollection.Item
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 8) {
            ZStack {
                thumbnail
                    .opacity(item.asset.flag == .reject ? 0.35 : 1)
                if item.asset.flag == .reject {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.red, .white)
                }
            }
            Text(item.displayName)
                .font(.callout)
                .fontWeight(isSelected ? .medium : .regular)
                .foregroundColor(isSelected ? .primary : .secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            if item.asset.rating > 0 {
                HStack(spacing: 2) {
                    Image(systemName: "star.fill")
                    Text("\(item.asset.rating)")
                }
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.yellow)
            }
            if item.asset.flag == .pick {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else if item.asset.flag == .reject {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.red)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private var thumbnail: some View {
        if let thumb = item.thumbnail {
            Image(decorative: thumb, scale: 1)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: 38, height: 38)
                .clipShape(RoundedRectangle(cornerRadius: 4))
        } else {
            RoundedRectangle(cornerRadius: 4)
                .fill(Color.secondary.opacity(0.15))
                .frame(width: 38, height: 38)
                .overlay(ProgressView().controlSize(.small))
        }
    }
}
#endif
