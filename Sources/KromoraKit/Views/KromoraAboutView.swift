#if os(macOS)
import AppKit
import SwiftUI
import Foundation

/// Bundle metadata used by the About window. Missing values identify an unbundled development run.
struct KromoraAboutMetadata: Equatable {
    let version: String
    let commitIdentifier: String?

    init(infoDictionary: [String: Any]) {
        version = Self.value(for: "CFBundleShortVersionString", in: infoDictionary)
            ?? "Development build"
        commitIdentifier = Self.value(for: "KromoraGitCommit", in: infoDictionary)
    }

    init(bundle: Bundle = .main) {
        self.init(infoDictionary: bundle.infoDictionary ?? [:])
    }

    var versionLabel: String {
        guard let commitIdentifier else { return "Version \(version)" }
        return "Version \(version) · \(commitIdentifier)"
    }

    private static func value(for key: String, in infoDictionary: [String: Any]) -> String? {
        guard let value = infoDictionary[key] as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// Text shown by the About window's Acknowledgements and Open Source License modals.
enum KromoraAboutContent {
    static let lutzyCredit =
        "Kromora began as a fork of LUTzy by tsvb. Original LUTzy copyright attribution to Tim is retained in the license."

    static let copyright = "Copyright © 2026 Last8 LLC. Developed by Last8 LLC."

    /// The Starter Looks acknowledgement from the bundled manifest.
    static func starterLooksAcknowledgement() -> String {
        struct Manifest: Decodable { let acknowledgement: String }
        let bundle = KromoraKitResourceBundle.bundle
        guard let url = bundle.url(
                forResource: "manifest", withExtension: "json", subdirectory: "KromoraResources/StarterLooks"
              ) ?? bundle.url(
                forResource: "manifest", withExtension: "json", subdirectory: "StarterLooks"
              ),
              let data = try? Data(contentsOf: url),
              let manifest = try? JSONDecoder().decode(Manifest.self, from: data)
        else { return "Starter Looks are original Kromora assets released under the MIT License." }
        return manifest.acknowledgement
    }

    /// The complete bundled MIT license text.
    static func licenseText() -> String {
        guard let url = KromoraKitResourceBundle.url(forResource: "LICENSE", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8)
        else { return "The MIT License text could not be loaded." }
        return text
    }
}

/// The app's About window, available from the standard macOS App menu in every build.
public struct KromoraAboutView: View {
    public static let windowID = "kromora-about"

    private enum Sheet: String, Identifiable {
        case acknowledgements, license
        var id: String { rawValue }
    }

    private let metadata: KromoraAboutMetadata
    @State private var sheet: Sheet?

    public init() {
        metadata = KromoraAboutMetadata()
    }

    public var body: some View {
        HStack(alignment: .top, spacing: 20) {
            Image(nsImage: NSApplication.shared.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 96, height: 96)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                Text("Kromora")
                    .font(.title.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Text(metadata.versionLabel)
                    .font(.subheadline.monospaced())
                    .foregroundStyle(.secondary)
                Text(KromoraAboutContent.copyright)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(.top, 6)
                Text(KromoraAboutContent.lutzyCredit)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 8)

                HStack {
                    Button("Acknowledgements") { sheet = .acknowledgements }
                    Button("Open Source License") { sheet = .license }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityLabel("About Kromora")
        .sheet(item: $sheet) { sheet in
            switch sheet {
            case .acknowledgements:
                KromoraAboutModal(title: "Acknowledgements") {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("LUTzy").font(.headline)
                        Text(KromoraAboutContent.lutzyCredit)
                        Link("View the original LUTzy project", destination: Self.lutzyURL)
                        Text("Starter Looks").font(.headline).padding(.top, 4)
                        Text(KromoraAboutContent.starterLooksAcknowledgement())
                    }
                }
            case .license:
                KromoraAboutModal(title: "Open Source License") {
                    Text(KromoraAboutContent.licenseText())
                        .font(.body.monospaced())
                }
            }
        }
    }

    private static let lutzyURL = URL(string: "https://github.com/tsvb/lutzy")!
}

/// A titled, dismissible scrolling modal presented from the About window.
private struct KromoraAboutModal<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Text(title)
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
                .padding(.vertical, 12)
            Divider()
            ScrollView {
                content
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            Divider()
            HStack {
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 460, height: 360)
    }
}
#endif
