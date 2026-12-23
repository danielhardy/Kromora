import SwiftUI

/// The always-visible culling surface shared by Library and Edit.
///
/// Keyboard shortcuts are fast once learned, but they are not the interface: every flag, rating,
/// and filter operation is available here with its current state visible at a glance.
struct CullingBarView: View {
    let viewModel: AppViewModel
    @Bindable var collection: ImageCollection
    var isCompact: Bool = false
    /// Edit sits this bar on the photo canvas so the preview and filmstrip share one plane.
    /// Library keeps the secondary chrome of the grid.
    var surface: Color = KromoraTheme.secondaryChrome

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: isCompact ? 6 : 10) {
                if let item = collection.selectedItem {
                    CullingSelectionControls(
                        item: item,
                        isCompact: isCompact,
                        onFlag: { flag in
                            viewModel.setFocusedFlag(flag)
                        },
                        onRating: { rating in
                            viewModel.setFocusedRating(rating)
                        }
                    )
                } else {
                    Label("Select a photo to rate it", systemImage: "photo")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Divider()
                    .frame(height: isCompact ? 20 : 24)

                LibraryFilterControls(collection: collection, viewModel: viewModel, isCompact: isCompact)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, isCompact ? 4 : 7)
        }
        .background(surface)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Photo culling controls")
    }
}

extension View {
    /// Grows a button's label to the 44pt touch minimum on iOS. It must wrap the label, not the
    /// `Button`: a frame outside the button leaves the tappable area at the label's own size.
    /// macOS keeps its pointer-sized layout.
    fileprivate func touchTarget() -> some View {
        #if os(iOS)
            frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
        #else
            self
        #endif
    }
}

private struct CullingSelectionControls: View {
    @Bindable var item: ImageCollection.Item
    let isCompact: Bool
    let onFlag: (PhotoFlag) -> Void
    let onRating: (Int) -> Void

    var body: some View {
        HStack(spacing: isCompact ? 6 : 8) {
            Button {
                onFlag(item.asset.flag == .pick ? .none : .pick)
            } label: {
                Label(
                    "Pick",
                    systemImage: item.asset.flag == .pick ? "checkmark.circle.fill" : "checkmark.circle"
                )
                .touchTarget()
            }
            .buttonStyle(.bordered)
            .controlSize(isCompact ? .small : .regular)
            .tint(item.asset.flag == .pick ? .green : .secondary)
            .help("Mark as Pick (P)")
            .accessibilityValue(item.asset.flag == .pick ? "On" : "Off")

            Button {
                onFlag(item.asset.flag == .reject ? .none : .reject)
            } label: {
                Label(
                    "Reject",
                    systemImage: item.asset.flag == .reject ? "xmark.circle.fill" : "xmark.circle"
                )
                .touchTarget()
            }
            .buttonStyle(.bordered)
            .controlSize(isCompact ? .small : .regular)
            .tint(item.asset.flag == .reject ? .red : .secondary)
            .help("Mark as Reject (X)")
            .accessibilityValue(item.asset.flag == .reject ? "On" : "Off")

            HStack(spacing: 2) {
                ForEach(1...5, id: \.self) { rating in
                    Button {
                        onRating(rating == item.asset.rating ? 0 : rating)
                    } label: {
                        Image(systemName: rating <= item.asset.rating ? "star.fill" : "star")
                            .foregroundStyle(rating <= item.asset.rating ? .yellow : .secondary)
                            .contentShape(Rectangle())
                            .touchTarget()
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, isCompact ? 2 : 4)
                    .help(
                        rating == item.asset.rating
                            ? "Clear rating (0)"
                            : "Rate \(rating) stars (\(rating))"
                    )
                    .accessibilityLabel("\(rating) stars")
                    .accessibilityValue(rating == item.asset.rating ? "Selected" : "Not selected")
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Star rating, currently \(item.asset.rating) of 5")
        }
    }
}

struct LibraryFilterControls: View {
    @Bindable var collection: ImageCollection
    let viewModel: AppViewModel
    let isCompact: Bool
    @State private var isFacetPopoverPresented = false

    private var isPortableWindowed: Bool { collection.isPortableWindowed }

    private var currentFilter: LibraryFilter {
        isPortableWindowed ? viewModel.libraryPresentation.query.filter : collection.filter
    }

    private var countText: String {
        if let total = collection.portableTotalCount, isPortableWindowed {
            return "\(collection.items.count) of \(total)"
        }
        return "\(collection.filteredItemCount) of \(collection.items.count)"
    }

    private var isFiltered: Bool { currentFilter.isFiltered }

    var body: some View {
        HStack(spacing: isCompact ? 6 : 8) {
            if isCompact, isPortableWindowed {
                // The filmstrip has no sidebar, so the metadata filters open in a popover.
                Button {
                    isFacetPopoverPresented.toggle()
                } label: {
                    Label(
                        "Filter",
                        systemImage: viewModel.libraryPresentation.query.facets.isActive
                            ? "line.3.horizontal.decrease.circle.fill"
                            : "line.3.horizontal.decrease.circle"
                    )
                    .font(.caption2)
                }
                .buttonStyle(.borderless)
                .foregroundStyle(
                    viewModel.libraryPresentation.query.facets.isActive
                        ? KromoraTheme.primaryAccent : Color.secondary
                )
                .help("Show or hide the metadata filters")
                .accessibilityLabel("Metadata filters")
                .popover(isPresented: $isFacetPopoverPresented, arrowEdge: .top) {
                    LibraryFacetSidebar(viewModel: viewModel)
                        .frame(height: 480)
                }
            } else {
                Label("Filter", systemImage: "line.3.horizontal.decrease.circle")
                    .font(isCompact ? .caption2 : .caption)
                    .foregroundStyle(.secondary)
            }

            Picker("Flag filter", selection: flagBinding) {
                ForEach(LibraryFlagFilter.allCases, id: \.self) { filter in
                    Text(filter.title).tag(filter)
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(isCompact ? .small : .regular)
            .neutralMenu()
            .focusable(false)
            .help("Filter by pick or reject status")

            Picker("Rating filter", selection: ratingBinding) {
                Text("Any rating").tag(LibraryRatingFilter.any)
                ForEach(1...5, id: \.self) { rating in
                    Text("\(rating)+ stars").tag(LibraryRatingFilter.minimum(rating))
                }
                Divider()
                ForEach(0...5, id: \.self) { rating in
                    Text("Exactly \(rating) stars").tag(LibraryRatingFilter.exact(rating))
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .controlSize(isCompact ? .small : .regular)
            .neutralMenu()
            .focusable(false)
            .help("Filter by star rating")

            Text(countText)
                .font(isCompact ? .caption2.monospacedDigit() : .caption.monospacedDigit())
                .foregroundStyle(.secondary)

            if isFiltered {
                Button("Clear") {
                    if isPortableWindowed {
                        viewModel.setPortableFilter(.all)
                    } else {
                        collection.clearFilter()
                    }
                }
                    .buttonStyle(.borderless)
                    .font(isCompact ? .caption2 : .caption)
                    .help("Clear culling filters")
            }
        }
    }

    private var flagBinding: Binding<LibraryFlagFilter> {
        Binding(
            get: { currentFilter.flag },
            set: { value in
                if isPortableWindowed {
                    var filter = viewModel.libraryPresentation.query.filter
                    filter.flag = value
                    viewModel.setPortableFilter(filter)
                } else {
                    var filter = collection.filter
                    filter.flag = value
                    collection.setFilter(filter)
                }
            }
        )
    }

    private var ratingBinding: Binding<LibraryRatingFilter> {
        Binding(
            get: { currentFilter.rating },
            set: { value in
                if isPortableWindowed {
                    var filter = viewModel.libraryPresentation.query.filter
                    filter.rating = value
                    viewModel.setPortableFilter(filter)
                } else {
                    var filter = collection.filter
                    filter.rating = value
                    collection.setFilter(filter)
                }
            }
        )
    }
}
