#if os(macOS)
import AppKit
import SwiftUI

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
