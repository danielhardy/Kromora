#if os(macOS)
import SwiftUI

/// The app-wide Settings surface. Folder defaults are intentionally separate from the currently
/// open source/Look folders: changing one changes where a future panel starts, not existing files.
public struct KromoraSettingsView: View {
    @Bindable private var settings: KromoraSettings
    private let editDatabaseFileURL: URL?
    private let fileDialog: any FileDialogProviding
    private let workspace: any WorkspaceRevealing
    private let openLibraryManager: @MainActor () -> Void
    @State private var sourceTestMessage = ""
    @State private var exportTestMessage = ""
    @State private var editDatabaseURL: URL?
    @State private var libraryChooser: ActiveLibraryChooser
    @State private var didResetOnboarding = false

    public init(
        settings: KromoraSettings,
        editDatabaseURL: URL?,
        fileDialog: any FileDialogProviding = AppKitFileDialog(),
        workspace: any WorkspaceRevealing = AppKitWorkspaceRevealer(),
        openWindow: @escaping @MainActor () -> Void = {},
        releaseLibrary: @escaping @MainActor () async -> LibraryReleaseOutcome = { .released }
    ) {
        _settings = Bindable(wrappedValue: settings)
        self.editDatabaseFileURL = editDatabaseURL
        self.fileDialog = fileDialog
        self.workspace = workspace
        self.openLibraryManager = openWindow
        _libraryChooser = State(initialValue: ActiveLibraryChooser(
            selection: settings.activeLibrary, fileDialog: fileDialog, releaseLibrary: releaseLibrary))
    }

    private var maskOverlaySection: some View {
        Section {
            Picker("Overlay style", selection: $settings.maskOverlayAppearance.inspection) {
                ForEach(MaskInteractionState.OverlayInspection.allCases, id: \.self) {
                    Text($0.title).tag($0)
                }
            }
            ColorPicker(
                "Overlay color",
                selection: Binding(
                    get: { settings.maskOverlayAppearance.color.color },
                    set: { color in
                        if let value = MaskOverlayColor(color) {
                            settings.maskOverlayAppearance.color = value
                        }
                    }),
                supportsOpacity: false
            )
            .disabled(settings.maskOverlayAppearance.inspection == .grayscale)
            LabeledContent("Overlay opacity") {
                HStack {
                    Slider(value: $settings.maskOverlayAppearance.opacity, in: 0.05...1)
                    Text("\(Int((settings.maskOverlayAppearance.opacity * 100).rounded()))%")
                        .monospacedDigit()
                        .frame(width: 40, alignment: .trailing)
                }
            }
        } header: {
            Text("Masking")
        } footer: {
            Text(
                "The overlay shows what a mask selects. It is for viewing only and never changes "
                    + "your edit or export. Press O while masking to show or hide it.")
        }
    }

    private var librarySection: some View {
        Section {
            LabeledContent("Library") {
                Text(libraryChooser.displayPath)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            HStack {
                Button("Choose Library…") { Task { await libraryChooser.choose() } }
                    .accessibilityLabel("Choose Library")
                Button("Use Default Library") { Task { await libraryChooser.useDefault() } }
                    .disabled(libraryChooser.isUsingDefault)
                Spacer()
            }
            HStack {
                Button("Export Library…") { openLibraryManager() }
                Button("Import Library…") { openLibraryManager() }
                Button("Manage Libraries…", systemImage: "books.vertical") { openLibraryManager() }
            }
            if !libraryChooser.errorMessage.isEmpty {
                Text(libraryChooser.errorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if !libraryChooser.statusMessage.isEmpty {
                Text(libraryChooser.statusMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Library location")
        } footer: {
            Text("The library you choose is used the next time Kromora launches. The current library is not moved or changed.")
        }
    }

    /// The edit store may not create its persistent file until the first successful save.
    /// A requested on-disk URL is therefore only revealable once the file exists.
    static func revealableEditDatabaseURL(for url: URL?) -> URL? {
        KromoraSettings.revealableEditDatabaseURL(for: url)
    }

    public var body: some View {
        Form {
            Section {
                AppearanceModePicker(selection: $settings.appearanceMode)
            } header: {
                Text("Appearance")
            } footer: {
                Text("System follows the macOS appearance. Light and Dark stay fixed.")
            }

            Section {
                Toggle(
                    "Open the first photo when entering Edit",
                    isOn: $settings.openFirstPhotoWhenEnteringEdit
                )
                .accessibilityLabel("Open the first photo when entering Edit")
                .accessibilityHint(
                    "When no photo is selected, switching to Edit opens the first photo in the library"
                )
            } header: {
                Text("Library")
            } footer: {
                Text(
                    "When no photo is selected, Edit opens the first photo in the library. "
                        + "When off, choose a photo in the Library before switching to Edit."
                )
            }

            librarySection

            Section {
                Button("Reset First-Run Experience") {
                    FirstRunOnboarding.reset()
                    didResetOnboarding = true
                }
                .accessibilityHint("Shows the welcome again the next time the main app opens")
                if didResetOnboarding {
                    Text("The welcome will appear the next time the main app opens.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Welcome")
            } footer: {
                Text("Replays the welcome and tour choices. Your library, edits, and other settings are not changed.")
            }

            maskOverlaySection

            folderSection(
                kind: .source,
                status: settings.sourceFolderStatus,
                testMessage: $sourceTestMessage
            )
            folderSection(
                kind: .export,
                status: settings.exportFolderStatus,
                testMessage: $exportTestMessage
            )

            Section {
                HStack {
                    Label("User Looks and LUTs", systemImage: "wand.and.stars")
                    Spacer()
                    Text(settings.userLookFolderURL.lastPathComponent)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text("User-created and imported Looks are stored here. Bundled Looks, if added later, are separate.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Reveal User Looks Folder") {
                    if !settings.revealUserLookFolder() {
                        sourceTestMessage = "The User Looks folder could not be opened."
                    }
                }
                .accessibilityLabel("Reveal User Looks folder")
                .accessibilityHint("Open the canonical folder for user-created and imported Looks")
            } header: {
                Text("Look storage")
            }

            Section {
                if let editDatabaseURL {
                    HStack {
                        Label("Edit database", systemImage: "externaldrive")
                        Spacer()
                        Text(editDatabaseURL.lastPathComponent)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Button("Reveal Edit Database in Finder") {
                        workspace.reveal([editDatabaseURL])
                    }
                    .accessibilityLabel("Reveal Edit Database in Finder")
                    .accessibilityHint("Open Finder with Kromora's edit database selected")
                } else {
                    Text("The edit database is running in memory and cannot be revealed in Finder.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Edit storage")
            } footer: {
                Text("Reveal the on-disk edit database for backup or support requests.")
            }
        }
        .formStyle(.grouped)
        .padding()
        .frame(width: 560)
        .task {
            settings.refreshFolderStatus()
            editDatabaseURL = Self.revealableEditDatabaseURL(for: editDatabaseFileURL)
        }
        .onChange(of: editDatabaseFileURL) { _, newURL in
            editDatabaseURL = Self.revealableEditDatabaseURL(for: newURL)
        }
    }

    @ViewBuilder
    private func folderSection(
        kind: KromoraFolderKind,
        status: KromoraFolderStatus,
        testMessage: Binding<String>
    ) -> some View {
        Section {
            HStack {
                Label(kind.title, systemImage: "folder")
                Spacer()
                Text(kind == .export && !status.isConfigured
                     ? "Pictures/\(KromoraStorage.defaultExportDirectoryName)"
                     : statusLabel(status))
                    .foregroundStyle(status.isAvailable ? Color.secondary : Color.orange)
                    .lineLimit(1)
            }
            if let displayName = status.displayName {
                Text(displayName)
                    .font(.callout)
                    .accessibilityLabel("Configured folder: " + displayName)
            } else {
                Text("Not configured — Kromora will use the folder you choose each time.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Button("Choose…") { Task { await chooseFolder(kind) } }
                    .accessibilityLabel("Choose " + kind.title)
                Button("Test") {
                    testMessage.wrappedValue = settings.testDefaultFolder(kind).message
                }
                .disabled(!status.isConfigured)
                .accessibilityLabel("Test " + kind.title)
                ResetIconButton("Reset \(kind.title) folder") { settings.resetDefaultFolder(kind) }
                    .disabled(!status.isConfigured)
                Spacer()
            }
            if !testMessage.wrappedValue.isEmpty {
                Text(testMessage.wrappedValue)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(testMessage.wrappedValue)
            }
        } header: {
            Text(kind == .source ? "Import defaults" : "Export defaults")
        } footer: {
            Text(kind == .source
                 ? "Used as the starting location for future image and source-folder panels. It does not change the open source folder."
                 : "Exports default to Pictures/\(KromoraStorage.defaultExportDirectoryName) unless you choose another folder. This does not move or rewrite existing files.")
        }
    }

    private func statusLabel(_ status: KromoraFolderStatus) -> String {
        switch status.availability {
        case .notConfigured: return "Not set"
        case .available: return "Ready"
        case .unavailable: return "Unavailable — choose again"
        case .inaccessible: return "Access needed — choose again"
        }
    }

    private func chooseFolder(_ kind: KromoraFolderKind) async {
        let url = await fileDialog.chooseFolder(
            title: "Choose " + kind.title,
            prompt: "Use Folder",
            startingAt: settings.status(for: kind).url
                ?? (kind == .export ? KromoraStorage.defaultExportDirectory() : nil),
            canCreateDirectories: kind == .export
        )
        guard let url else { return }
        let access = SecurityScopedResourceAccess.systemGranted(for: url)
        guard settings.setDefaultFolder(url, for: kind, access: access) else {
            let message = "Kromora could not save access to " + url.lastPathComponent
                + ". Choose the folder again to grant permission."
            if kind == .source { sourceTestMessage = message } else { exportTestMessage = message }
            return
        }
        if kind == .source { sourceTestMessage = "Ready for future imports." }
        else { exportTestMessage = "Ready for future exports." }
    }
}
#endif
