#if os(macOS)
import SwiftUI
import UniformTypeIdentifiers

/// Modal sheet for deriving a `.cube` Look from a (RAW, JPG) pair.
/// Scratch-mode: the derived Look lives in `coordinator.derivedLUT` until the
/// user clicks Save. Observes `DeriveCoordinator` directly rather than the
/// whole app view model — this sheet touches nothing else.
struct RecipeExtractorSheet: View {
    let coordinator: DeriveCoordinator
    private let fileDialog: any FileDialogProviding
    @Environment(\.dismiss) private var dismiss

    @State private var rawURL: URL?
    @State private var jpgURL: URL?

    init(
        coordinator: DeriveCoordinator,
        fileDialog: any FileDialogProviding = AppKitFileDialog()
    ) {
        self.coordinator = coordinator
        self.fileDialog = fileDialog
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header

            VStack(spacing: 8) {
                filePickerRow(
                    label: "RAW",
                    url: rawURL,
                    placeholder: "Choose RAW/DNG…",
                    onPick: pickRAW
                )
                filePickerRow(
                    label: "JPG",
                    url: jpgURL,
                    placeholder: "Choose JPG…",
                    onPick: pickJPG
                )
            }

            if coordinator.isDeriving {
                progressBlock
            }

            if let report = coordinator.report, !coordinator.isDeriving {
                Divider()
                RecipeReportView(report: report)
            }

            Spacer(minLength: 0)

            footerButtons
        }
        .padding(20)
        .frame(width: 540)
        .frame(minHeight: coordinator.report == nil ? 280 : 540)
        .background(KromoraTheme.windowBackground)
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Derive Look from JPG")
                .font(.title2.bold())
            Text("Extract a .cube Look from a (RAW, JPG) pair by comparing pixel correspondences. The JPG must be the same uncropped frame as the RAW. The derived Look lives as a preview until you save it.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - File picker rows

    private func filePickerRow(
        label: String,
        url: URL?,
        placeholder: String,
        onPick: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            Text(label)
                .font(.caption.bold())
                .foregroundStyle(.secondary)
                .frame(width: 36, alignment: .trailing)

            HStack {
                Image(systemName: url == nil ? "doc" : "doc.fill")
                    .foregroundStyle(url == nil ? .secondary : .primary)
                Text(url?.lastPathComponent ?? placeholder)
                    .foregroundStyle(url == nil ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))

            Button("Choose…") { onPick() }
                .neutralActionButton()
        }
    }

    // MARK: - Progress block

    private var progressBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            ProgressView(value: coordinator.progress)
            Text(coordinator.stage)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: - Footer buttons

    private var footerButtons: some View {
        HStack {
            Button("Close") {
                coordinator.dismiss()
                dismiss()
            }
            .neutralActionButton()
            .keyboardShortcut(.cancelAction)

            Spacer()

            if coordinator.derivedLUT != nil && !coordinator.isDeriving {
                Button("Save to Look Folder…") {
                    coordinator.saveDialog()
                }
                .neutralActionButton()
            }

            Button("Derive") {
                if let r = rawURL, let j = jpgURL {
                    coordinator.derive(rawURL: r, jpgURL: j)
                }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(rawURL == nil || jpgURL == nil || coordinator.isDeriving)
        }
    }

    // MARK: - File pickers

    private func pickRAW() {
        Task { await chooseRAW() }
    }

    private func pickJPG() {
        Task { await chooseJPG() }
    }

    private func chooseRAW() async {
        // RAW + DNG types — match what ImageDecoder knows how to load
        var types: [UTType] = [.rawImage]
        if let dng = UTType(filenameExtension: "dng") { types.append(dng) }
        for ext in ["cr2", "cr3", "nef", "arw", "orf", "raf", "rw2", "pef", "srw"] {
            if let t = UTType(filenameExtension: ext) { types.append(t) }
        }
        if let url = await fileDialog.chooseFiles(
            title: "Select RAW or DNG",
            allowedContentTypes: types,
            allowsMultipleSelection: false,
            startingAt: nil
        )?.first {
            rawURL = url
        }
    }

    private func chooseJPG() async {
        if let url = await fileDialog.chooseFiles(
            title: "Select JPG",
            allowedContentTypes: [.jpeg],
            allowsMultipleSelection: false,
            startingAt: nil
        )?.first {
            jpgURL = url
        }
    }
}
#endif
