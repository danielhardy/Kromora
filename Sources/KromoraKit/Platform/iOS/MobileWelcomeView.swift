#if os(iOS)
    import SwiftUI
    import UIKit

    /// What the welcome asked for. The shell runs it once the welcome has been dismissed, so a
    /// picker is never presented over a sheet that is still leaving.
    enum MobileWelcomeChoice {
        case photos, files, samples, empty
    }

    /// The first screen of a new install: a sample photo over the ways to start.
    @MainActor
    struct MobileWelcomeView: View {
        let canImport: Bool
        let onChoose: (MobileWelcomeChoice) -> Void

        var body: some View {
            GeometryReader { geometry in
                ScrollView {
                    VStack(spacing: 0) {
                        hero(height: geometry.size.height * 0.5)
                        introduction
                        Spacer(minLength: 24)
                        actions
                    }
                    .frame(minHeight: geometry.size.height)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
            .background(KromoraTheme.canvasBackground)
            .ignoresSafeArea(edges: .top)
        }

        private func hero(height: Double) -> some View {
            Color.clear
                .frame(height: height)
                .overlay {
                    if let url = StarterSampleLibrary.urls.first,
                        let image = UIImage(contentsOfFile: url.path)
                    {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                    }
                }
                .clipped()
                .overlay(alignment: .bottomLeading) {
                    appIcon
                        .padding(.leading, 24)
                        .offset(y: 32)
                }
                .accessibilityHidden(true)
        }

        @ViewBuilder
        private var appIcon: some View {
            let shape = RoundedRectangle(cornerRadius: 14)
            if let icon = Self.bundleIcon {
                Image(uiImage: icon)
                    .resizable()
                    .frame(width: 64, height: 64)
                    .clipShape(shape)
            } else {
                Text("K")
                    .font(.largeTitle.weight(.bold))
                    .foregroundStyle(KromoraTheme.primaryAccent)
                    .frame(width: 64, height: 64)
                    .background(Color.black, in: shape)
            }
        }

        private static var bundleIcon: UIImage? {
            let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any]
            let primary = icons?["CFBundlePrimaryIcon"] as? [String: Any]
            let files = primary?["CFBundleIconFiles"] as? [String]
            return files?.last.flatMap { UIImage(named: $0) }
        }

        private var introduction: some View {
            VStack(alignment: .leading, spacing: 8) {
                Text("Welcome to Kromora")
                    .font(.title.weight(.bold))
                    .accessibilityAddTraits(.isHeader)
                Text(
                    "Sort your photos, edit RAW and JPEG, and export finished images. "
                        + "Your originals are never changed."
                )
                .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 24)
            .padding(.top, 48)
        }

        private var actions: some View {
            VStack(spacing: 10) {
                Group {
                    Button {
                        onChoose(.photos)
                    } label: {
                        Label("Import from Photos", systemImage: "photo.on.rectangle")
                    }
                    .buttonStyle(FirstRunButtonStyle(isProminent: true))
                    .accessibilityIdentifier("welcome.photos")
                    HStack(spacing: 10) {
                        Button {
                            onChoose(.files)
                        } label: {
                            Label("From Files", systemImage: "folder")
                        }
                        .accessibilityIdentifier("welcome.files")
                        Button("Try \(StarterSampleLibrary.urls.count) Samples") {
                            onChoose(.samples)
                        }
                        .accessibilityIdentifier("welcome.samples")
                    }
                    .buttonStyle(FirstRunButtonStyle())
                }
                .disabled(!canImport)
                Button {
                    onChoose(.empty)
                } label: {
                    Text("Start with an empty library")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("welcome.startEmpty")
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 16)
        }
    }

    /// Shown when Photos access is off: why the chosen photos cannot be read, and both ways on.
    @MainActor
    struct MobilePhotosAccessSheet: View {
        let onRetry: () -> Void
        let onChooseFiles: () -> Void
        let onCancel: () -> Void
        @Environment(\.openURL) private var openURL

        static let title = "Photos access is off"
        static let detail =
            "Kromora needs access to Photos to copy the originals you choose. Allow it in "
            + "Settings and try again, or import from Files instead."

        var body: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(Self.title)
                        .font(.title2.weight(.bold))
                        .accessibilityAddTraits(.isHeader)
                    Text(Self.detail)
                        .foregroundStyle(.secondary)
                    VStack(spacing: 10) {
                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                openURL(url)
                            }
                        }
                        .buttonStyle(FirstRunButtonStyle(isProminent: true))
                        HStack(spacing: 10) {
                            Button("Try Again", action: onRetry)
                            Button("From Files", action: onChooseFiles)
                        }
                        .buttonStyle(FirstRunButtonStyle())
                        Button("Cancel", role: .cancel, action: onCancel)
                            .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .padding(.top, 12)
                }
                .padding(24)
            }
            .presentationDetents([.medium, .large])
        }
    }
#endif
