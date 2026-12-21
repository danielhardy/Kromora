#if os(macOS)
import SwiftUI

enum StarterSampleLibrary {
    static var urls: [URL] {
        ["DSC01979", "DSC03161", "DSC06905"].compactMap { name in
            KromoraKitResourceBundle.bundle.url(
                forResource: name, withExtension: "jpg", subdirectory: "KromoraResources/SamplePhotos")
        }
    }

    @MainActor
    static func openForEditing(
        viewModel: AppViewModel, completion: (@MainActor (ImportOutcomeSummary?) -> Void)? = nil
    ) {
        viewModel.inspectorState.isPresented = true
        viewModel.openImages(urls: urls, completion: completion)
    }

    @MainActor
    static func prepareTour(viewModel: AppViewModel, completion: @escaping @MainActor (Bool) -> Void) {
        if let library = viewModel.portableLibrary, library.assetCount > 0 {
            completion(true)
            return
        }
        let sampleURLs = urls
        guard !sampleURLs.isEmpty else {
            viewModel.presentError("The included sample photos could not be found.")
            completion(false)
            return
        }
        viewModel.openImages(urls: sampleURLs) { outcome in
            completion((outcome?.imported ?? 0) + (outcome?.duplicates ?? 0) > 0)
        }
    }
}

struct WelcomeView: View {
    let canImportIntoLibrary: Bool
    let onImport: () -> Void
    let onPhotos: () -> Void
    let onSamples: () -> Void
    let onTour: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            HStack(spacing: 16) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 56, height: 56)
                    .accessibilityHidden(true)
                Text("Welcome to Kromora")
                    .font(.largeTitle.weight(.semibold))
            }

            Text("Build a portable photo library, make a first edit, and export a finished image.")
                .foregroundStyle(.secondary)
                .font(.body.weight(.medium))

            HStack(alignment: .top, spacing: 16) {
                choiceCard(
                    title: "Import Photos",
                    detail: "From your computer",
                    symbol: "photo.badge.plus",
                    recommended: true,
                    isEnabled: canImportIntoLibrary,
                    action: onImport
                )
                choiceCard(
                    title: "From Photos Library",
                    detail: "Already on this Mac",
                    symbol: "photo.on.rectangle",
                    isEnabled: canImportIntoLibrary,
                    action: onPhotos
                )
                choiceCard(
                    title: "Sample Library",
                    detail: "\(StarterSampleLibrary.urls.count) photos to explore",
                    symbol: "square.stack.3d.up",
                    isEnabled: canImportIntoLibrary,
                    action: onSamples
                )
            }

            Divider()

            HStack(spacing: 12) {
                Button("Start with an empty library", action: onDismiss)
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("welcome.startEmpty")
                Text("·")
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
                Button("Take the quick tour", action: onTour)
                    .buttonStyle(.plain)
            }
            .font(.body.weight(.semibold))
            .foregroundStyle(KromoraTheme.primaryAccent)
            .frame(maxWidth: .infinity)
        }
        .padding(32)
        .frame(width: 760)
        .tint(KromoraTheme.primaryAccent)
    }

    private func choiceCard(
        title: String,
        detail: String,
        symbol: String,
        recommended: Bool = false,
        isEnabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 12) {
                Image(systemName: symbol)
                    .font(.system(size: 21, weight: .medium))
                    .foregroundStyle(KromoraTheme.primaryAccent)
                    .frame(width: 54, height: 54)
                    .background(KromoraTheme.primaryAccent.opacity(0.13), in: Circle())

                Text(title)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)

                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 150)
            .padding(.horizontal, 10)
            .padding(.vertical, 18)
            .background(KromoraTheme.secondaryChrome, in: RoundedRectangle(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14)
                    .strokeBorder(
                        recommended ? KromoraTheme.primaryAccent : Color.clear,
                        lineWidth: 2
                    )
            }
            .overlay(alignment: .top) {
                if recommended {
                    Text("RECOMMENDED")
                        .font(.caption2.weight(.bold))
                        .tracking(0.3)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(KromoraTheme.primaryAccent, in: Capsule())
                        .offset(y: -11)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .accessibilityLabel(
            recommended ? "Import Photos, recommended. \(detail)" : "\(title). \(detail)")
    }
}

struct WorkflowTourView: View {
    @MainActor
    static func showEdit(viewModel: AppViewModel) {
        guard viewModel.navigate(to: .edit) else { return }
        viewModel.inspectorState.isPresented = true
    }

    enum Page: Int, CaseIterable {
        case library, edit, export

        var title: String {
            switch self {
            case .library: "Library"
            case .edit: "Edit"
            case .export: "Export"
            }
        }

        var detail: String {
            switch self {
            case .library:
                "Import photos into your open library, then browse, rate, and pick the frames you want to develop."
            case .edit:
                "Choose a photo to open the editor. Adjustments are non-destructive and each guided step can be undone."
            case .export:
                "Export the edited photo with ⌘S. Your library keeps the original and edit history together."
            }
        }

        var symbol: String {
            switch self {
            case .library: "square.grid.2x2"
            case .edit: "slider.horizontal.3"
            case .export: "square.and.arrow.up"
            }
        }

        var actionTitle: String {
            switch self {
            case .library: "Show Library"
            case .edit: "Show Edit"
            case .export: "Open Export…"
            }
        }
    }

    @State private var page: Page = .library
    let onAction: (Page) -> Void
    let onDone: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                Text("Quick tour")
                    .font(.title2.weight(.semibold))
                Spacer()
                Text("\(page.rawValue + 1) of \(Page.allCases.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Label(page.title, systemImage: page.symbol)
                .font(.title3.weight(.medium))
            Text(page.detail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(page.actionTitle) { onAction(page) }
                .neutralActionButton()
            HStack {
                if page != .library {
                    Button("Back") { page = Page(rawValue: page.rawValue - 1) ?? .library }
                }
                Spacer()
                if page == .export {
                    Button("Done", action: onDone).keyboardShortcut(.defaultAction)
                } else {
                    Button("Next") { page = Page(rawValue: page.rawValue + 1) ?? .export }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(26)
        .frame(width: 400)
    }
}

struct KeyboardShortcutReferenceView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private let entries = KeyboardShortcutCatalog.all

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
        .frame(width: 460, height: 480)
    }
}

@MainActor
struct GuidedEditStep: Identifiable {
    let id: String
    let title: String
    let note: String
    let symbol: String
    let apply: (inout EditDocument) -> Void

    static let all: [GuidedEditStep] = [
        GuidedEditStep(
            id: "exposure", title: "Brighten the image",
            note: "Exposure moves the whole image up or down.", symbol: "sun.max"
        ) {
            $0.light.exposure = min(
                LightAdjustments.exposureRange.upperBound, $0.light.exposure + 0.35)
        },
        GuidedEditStep(
            id: "shadows", title: "Open the shadows",
            note: "Shadows bring detail out of darker areas.", symbol: "sun.haze"
        ) {
            $0.light.shadows = min(LightAdjustments.shadowsRange.upperBound, $0.light.shadows + 22)
        },
        GuidedEditStep(
            id: "contrast", title: "Add a little contrast",
            note: "Contrast increases separation between dark and bright tones.",
            symbol: "circle.lefthalf.filled"
        ) {
            $0.light.contrast = min(
                LightAdjustments.contrastRange.upperBound, $0.light.contrast + 0.12)
        },
    ]
}

struct GuidedEditCards: View {
    let viewModel: AppViewModel
    @AppStorage("guidedEditCardsDismissed") private var dismissed = false

    var body: some View {
        if !dismissed {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Label("Try a first edit", systemImage: "wand.and.stars")
                        .font(.headline)
                    Spacer()
                    Button {
                        dismissed = true
                    } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss guided edit cards")
                }
                Text("Each step makes one normal, undoable edit.")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(GuidedEditStep.all) { step in
                    Button {
                        viewModel.updateDocument(step.apply)
                    } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: step.symbol).frame(width: 18)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(step.title).font(.subheadline.weight(.medium))
                                Text(step.note).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "plus.circle")
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Apply as a single undoable edit")
                    Divider()
                }
                HStack {
                    Spacer()
                    Button("Undo the last step") { viewModel.undo() }
                        .disabled(!viewModel.canUndo)
                        .buttonStyle(.link)
                }
            }
            .padding(14)
            .frame(maxWidth: 340)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(.white.opacity(0.12)))
            .padding(16)
        }
    }
}
#endif
