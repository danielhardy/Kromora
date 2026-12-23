import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Image-first picker for a mounted removable volume. It has no folder-navigation affordance on
/// purpose: the volume has already been selected from the Import menu and this sheet is only for
/// choosing files and explicitly adding them to the library.
struct RemovableMediaSelectorView: View {
    let viewModel: AppViewModel
    @Bindable var media: LibraryMediaWorkflowCoordinator
    let selectionModifiers: EventModifiers

    init(viewModel: AppViewModel, media: LibraryMediaWorkflowCoordinator, selectionModifiers: EventModifiers = []) {
        self.viewModel = viewModel
        self.media = media
        self.selectionModifiers = selectionModifiers
    }

    private var isFolder: Bool { media.importSource == .folder }

    /// Mac reads the live modifier state at click time; touch platforms inject it.
    private var extendsRange: Bool {
        #if os(macOS)
        NSEvent.modifierFlags.contains(.shift) || selectionModifiers.contains(.shift)
        #else
        selectionModifiers.contains(.shift)
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if media.isRemovableMediaScanning && media.removableMediaFiles.isEmpty {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Scanning \(media.removableMediaVolume?.name ?? "source")…")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if media.removableMediaFiles.isEmpty {
                ContentUnavailableView(
                    "No Supported Images",
                    systemImage: isFolder ? "folder" : "externaldrive",
                    description: Text("This \(isFolder ? "folder" : "volume") has no readable images Kromora can open.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                fileList
            }
            Divider()
            footer
        }
        #if os(macOS)
        .frame(minWidth: 720, minHeight: 540)
        #else
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 480)
        #endif
        .tint(KromoraTheme.primaryAccent)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 3) {
                Label(
                    media.removableMediaVolume?.name ?? (isFolder ? "Folder" : "Removable Media"),
                    systemImage: isFolder ? "folder" : "externaldrive.connected.to.line.below"
                )
                    .font(.headline)
                if let accessHint = media.removableMediaVolume?.accessHint {
                    Text(accessHint)
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            Spacer()
            if media.isRemovableMediaScanning && !media.removableMediaFiles.isEmpty {
                ProgressView()
                    .controlSize(.small)
                Text("Scanning…")
                    .foregroundStyle(.secondary)
                    .font(.callout)
            }
            if !media.removableMediaFiles.isEmpty {
                Text("\(media.removableMediaSelection.count) of \(media.removableMediaFiles.count) selected")
                    .foregroundStyle(.secondary)
                    .font(.callout)
            }
        }
        .padding(16)
    }

    private var fileList: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button("Select All") { viewModel.selectAllRemovableMedia() }
                    .neutralActionButton()
                Button("Select None") { viewModel.selectNoRemovableMedia() }
                    .neutralActionButton()
                libraryStatus
                Spacer()
                Text("Shift-click to select a range. Source files are not changed.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)

            if !media.removableMediaWarnings.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(media.removableMediaWarnings, id: \.self) { warning in
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18, pinnedViews: [.sectionHeaders]) {
                    ForEach(MediaVolumeDayGroup.groups(for: media.visibleRemovableMediaFiles)) { group in
                        Section {
                            LazyVGrid(
                                columns: [GridItem(.adaptive(minimum: Self.cellWidth), spacing: 10)],
                                alignment: .leading,
                                spacing: 10
                            ) {
                                ForEach(group.files) { file in
                                    cell(for: file)
                                }
                            }
                        } header: {
                            dayHeader(for: group)
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }
        }
    }

    private static let cellWidth: CGFloat = 128

    /// "12 of 240 already in library" with a filter toggle, plus checking progress while the
    /// background comparison is still running.
    @ViewBuilder
    private var libraryStatus: some View {
        let inLibrary = media.removableMediaInLibrary.count
        if inLibrary > 0 {
            Text("\(inLibrary) of \(media.removableMediaFiles.count) already in library")
                .font(.callout)
                .foregroundStyle(.secondary)
            Toggle("Hide", isOn: $media.hidesInLibraryRemovableMedia)
                #if os(macOS)
                .toggleStyle(.checkbox)
                #endif
                .help("Hide photos that are already in the library")
                .accessibilityLabel("Hide photos already in library")
        }
        if media.isCheckingRemovableMediaLibrary {
            ProgressView()
                .controlSize(.small)
            Text("Checking library… \(media.removableMediaLibraryChecked)/\(media.removableMediaFiles.count)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func dayHeader(for group: MediaVolumeDayGroup) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(group.day.map { $0.formatted(.dateTime.weekday(.wide).month(.wide).day().year()) } ?? "Unknown Date")
                .font(.headline)
            Text("\(group.files.count)")
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.vertical, 6)
        .background(.bar)
    }

    private func cell(for file: MediaVolumeFile) -> some View {
        let isSelected = media.removableMediaSelection.contains(file)
        let isInLibrary = media.removableMediaInLibrary.contains(file.id)
        return Button {
            if extendsRange {
                viewModel.selectRemovableMediaRange(to: file)
            } else {
                viewModel.toggleRemovableMediaSelection(file)
            }
        } label: {
            RemovableMediaThumbnail(url: file.url)
                .overlay(alignment: .topTrailing) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(isSelected ? Color.white : Color.white.opacity(0.85),
                                         isSelected ? KromoraTheme.primaryAccent : Color.black.opacity(0.35))
                        .padding(6)
                }
                .overlay(alignment: .bottomLeading) {
                    if isInLibrary {
                        Label("In library", systemImage: "checkmark.seal")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.regularMaterial, in: Capsule())
                            .padding(6)
                            .accessibilityHidden(true)
                    }
                }
                .overlay {
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(isSelected ? KromoraTheme.primaryAccent : Color.clear, lineWidth: 3)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(file.filename)
        .accessibilityLabel(file.filename)
        .accessibilityValue(
            (isInLibrary ? "Already in library, " : "") + (isSelected ? "Selected" : "Not selected")
        )
    }

    private var footer: some View {
        HStack {
            if let progress = media.removableMediaImportProgress {
                ProgressView(value: progress.fraction)
                    .frame(width: 130)
                Text(progress.cancelled
                     ? "Import cancelled"
                     : "Imported \(progress.imported), duplicate \(progress.duplicates), skipped \(progress.skipped), failed \(progress.failed)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Cancel") { viewModel.cancelRemovableMediaImport() }
                .neutralActionButton()
                .keyboardShortcut(.cancelAction)
            Button("Import Selected to Library") { viewModel.importSelectedRemovableMedia() }
                .keyboardShortcut(.defaultAction)
                .disabled(media.isRemovableMediaScanning || media.selectedRemovableMediaFiles.isEmpty)
        }
        .padding(16)
    }
}

private struct RemovableMediaThumbnail: View {
    let url: URL
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Rectangle()
                    .fill(Color.secondary.opacity(0.12))
                    .overlay { ProgressView().scaleEffect(0.55) }
            }
        }
        .frame(width: 128, height: 96)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .task(id: url) {
            image = await Self.makeThumbnail(url)
        }
    }

    @concurrent private static func makeThumbnail(_ url: URL) async -> CGImage? {
        Thumbnails.generateCGImage(from: url, maxPixelSize: 256)
    }
}
