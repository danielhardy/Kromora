#if os(iOS)
    import SwiftUI
    import UIKit

    enum MobileSettingsPage: Hashable {
        /// Opened from "Export library", which starts the export on arrival.
        case libraries(exportsOnArrival: Bool)
        case about
        case diagnostics
    }

    /// Settings, with Libraries and storage and About pushed over it.
    @MainActor
    struct MobileSettingsSheet: View {
        @Bindable var settings: KromoraSettings
        let onShowWelcome: () -> Void
        @State private var libraries: LibraryStorageModel
        @State private var path: [MobileSettingsPage]
        @Environment(\.dismiss) private var dismiss
        private let launch: AppLaunch

        private static let overlayColors: [(name: String, color: MaskOverlayColor)] = [
            ("Orange", .orange),
            ("Red", MaskOverlayColor(red: 1, green: 0.23, blue: 0.19, alpha: 1)),
            ("Green", MaskOverlayColor(red: 0.2, green: 0.72, blue: 0.35, alpha: 1)),
            ("Blue", MaskOverlayColor(red: 0.18, green: 0.45, blue: 1, alpha: 1)),
        ]

        private static var deviceName: String {
            UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        }

        init(
            launch: AppLaunch, path: [MobileSettingsPage] = [],
            onShowWelcome: @escaping () -> Void
        ) {
            self.launch = launch
            settings = launch.settings
            self.onShowWelcome = onShowWelcome
            _libraries = State(initialValue: LibraryStorageModel(launch: launch))
            _path = State(initialValue: path)
        }

        var body: some View {
            NavigationStack(path: $path) {
                Form {
                    librarySection
                    overlaySection
                    drawingSection
                    appSection
                }
                .navigationTitle("Settings")
                .toolbar { doneButton }
                .task { await libraries.load() }
                .navigationDestination(for: MobileSettingsPage.self) { page in
                    destination(page).toolbar { doneButton }
                }
            }
            .tint(KromoraTheme.primaryAccent)
        }

        private var doneButton: some ToolbarContent {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }

        @ViewBuilder
        private func destination(_ page: MobileSettingsPage) -> some View {
            switch page {
            case .libraries(let exportsOnArrival):
                LibraryStorageList(model: libraries, deviceName: Self.deviceName)
                    .navigationTitle("Libraries and storage")
                    .navigationBarTitleDisplayMode(.inline)
                    .task {
                        guard exportsOnArrival else { return }
                        await libraries.load()
                        await libraries.exportActiveLibrary()
                    }
            case .about:
                MobileAboutView()
            case .diagnostics:
                MobileDiagnosticReportView(launch: launch) { path.removeLast() }
            }
        }

        private var openLibraryName: String {
            libraries.entries.first(where: libraries.isOpen).map(LibraryStorageList.name(of:)) ?? ""
        }

        private var librarySection: some View {
            Section {
                NavigationLink(value: MobileSettingsPage.libraries(exportsOnArrival: false)) {
                    LabeledContent("Libraries and storage", value: openLibraryName)
                }
                Button {
                    path.append(.libraries(exportsOnArrival: true))
                } label: {
                    HStack {
                        Text("Export library").foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: "square.and.arrow.up")
                            .foregroundStyle(KromoraTheme.primaryAccent)
                            .accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Toggle("Show photo names", isOn: $settings.showPhotoNames)
            } header: {
                Text("Library")
            } footer: {
                Text(
                    "Your library is stored only on this \(Self.deviceName). "
                        + "To move it, export it.")
            }
        }

        private var overlaySection: some View {
            Section {
                HStack(spacing: 4) {
                    MaskOverlaySample(appearance: settings.maskOverlayAppearance)
                    Spacer(minLength: 4)
                    ForEach(Self.overlayColors, id: \.name) { swatch(name: $0.name, color: $0.color) }
                    ColorPicker(
                        "Custom overlay color", selection: $settings.maskOverlayColorSelection,
                        supportsOpacity: false
                    )
                    .labelsHidden()
                    .frame(minWidth: 36, minHeight: 44)
                }
                .disabled(settings.maskOverlayAppearance.inspection == .grayscale)
                Picker("Style", selection: $settings.maskOverlayAppearance.inspection) {
                    ForEach(MaskInteractionState.OverlayInspection.allCases, id: \.self) {
                        Text($0.title).tag($0)
                    }
                }
                HStack(spacing: 12) {
                    Text("Opacity")
                    Slider(value: $settings.maskOverlayAppearance.opacity, in: 0.05...1)
                        .accessibilityLabel("Overlay opacity")
                    Text("\(Int((settings.maskOverlayAppearance.opacity * 100).rounded()))%")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Mask overlay")
            } footer: {
                Text("Shows what a mask selects. It never appears in exported photos.")
            }
        }

        private func swatch(name: String, color: MaskOverlayColor) -> some View {
            let isSelected = settings.maskOverlayAppearance.color == color
            return Button {
                settings.maskOverlayAppearance.color = color
            } label: {
                Circle()
                    .fill(color.color)
                    .frame(width: 26, height: 26)
                    .padding(3)
                    .overlay {
                        if isSelected { Circle().strokeBorder(.primary, lineWidth: 2) }
                    }
                    .frame(width: 36, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("\(name) overlay")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }

        private var drawingSection: some View {
            Section {
                Toggle("Draw with Apple Pencil only", isOn: $settings.pencilOnlyDrawing)
            } footer: {
                Text("In masks and Retouch, only Apple Pencil draws. Fingers move the photo.")
            }
        }

        private var appSection: some View {
            Section("Kromora") {
                Button {
                    FirstRunOnboarding.reset()
                    onShowWelcome()
                    dismiss()
                } label: {
                    Text("Show welcome again")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                NavigationLink(value: MobileSettingsPage.diagnostics) {
                    Text("Diagnostic report")
                }
                NavigationLink(value: MobileSettingsPage.about) {
                    LabeledContent("About and licenses", value: KromoraAboutMetadata().version)
                }
            }
        }
    }

    /// A sample photo under the chosen overlay, so a color and opacity can be judged here.
    @MainActor
    private struct MaskOverlaySample: View {
        let appearance: MaskOverlayAppearance
        @State private var image: UIImage?

        var body: some View {
            Color.clear
                .frame(width: 96, height: 64)
                .overlay {
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .grayscale(appearance.inspection == .grayscale ? 1 : 0)
                    }
                }
                .overlay(alignment: .bottom) {
                    if appearance.inspection != .grayscale {
                        appearance.color.color
                            .opacity(appearance.opacity)
                            .frame(height: 32)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
                .task {
                    guard let url = StarterSampleLibrary.urls.dropFirst().first else { return }
                    image = await UIImage(contentsOfFile: url.path)?.byPreparingThumbnail(
                        ofSize: CGSize(width: 288, height: 192))
                }
        }
    }

    /// The shared report preview, with the system share sheet on top when the user asks for it.
    @MainActor
    private struct MobileDiagnosticReportView: View {
        @State private var model: DiagnosticReportModel
        let onCancel: () -> Void

        init(launch: AppLaunch, onCancel: @escaping () -> Void) {
            let deviceClass: DiagnosticSources.DeviceClass =
                UIDevice.current.userInterfaceIdiom == .pad ? .iPad : .iPhone
            _model = State(
                initialValue: DiagnosticReportModel {
                    await DiagnosticReport(
                        sources: .current(launch: launch, deviceClass: deviceClass)
                    ).text
                })
            self.onCancel = onCancel
        }

        var body: some View {
            DiagnosticReportPreview(model: model, onCancel: onCancel)
                .navigationTitle("Diagnostic report")
                .navigationBarTitleDisplayMode(.inline)
                .sheet(
                    isPresented: Binding(
                        get: { model.shareRequest != nil },
                        set: { if !$0 { model.finishSharing() } })
                ) {
                    if let text = model.shareRequest {
                        MobileExportActivitySheet(text: text) { model.finishSharing() }
                    }
                }
        }
    }

    @MainActor
    private struct MobileAboutView: View {
        private let metadata = KromoraAboutMetadata()
        private static let lutzyURL = URL(string: "https://github.com/tsvb/lutzy")!

        var body: some View {
            Form {
                Section {
                    Text("Kromora").font(.title2.weight(.semibold))
                    Text(metadata.versionLabel).foregroundStyle(.secondary)
                    Text(KromoraAboutContent.copyright).font(.footnote)
                }
                Section("Acknowledgements") {
                    Text(KromoraAboutContent.lutzyCredit)
                    Link("View the original LUTzy project", destination: Self.lutzyURL)
                    Text(KromoraAboutContent.starterLooksAcknowledgement())
                }
                Section("Open source license") {
                    Text(KromoraAboutContent.licenseText())
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
            }
            .navigationTitle("About")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
#endif
