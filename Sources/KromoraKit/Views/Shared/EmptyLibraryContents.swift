import SwiftUI

/// The full-width capsule actions of the first-run screens: one filled with the accent, the others
/// quiet.
struct FirstRunButtonStyle: ButtonStyle {
    var isProminent = false
    var height: Double = 52
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .foregroundStyle(isProminent ? Color(white: 0.08) : .primary)
            .frame(maxWidth: .infinity, minHeight: height)
            .background {
                Capsule().fill(
                    isProminent ? KromoraTheme.primaryAccent : Color.primary.opacity(0.1))
            }
            .contentShape(Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.7 : 1) : 0.4)
    }
}

/// What a library with no photos shows: where the photos come from and the ways to add some. It
/// fills its window; the text and actions keep `contentWidth`.
struct EmptyLibraryContents: View {
    let canImport: Bool
    var contentWidth: Double = 420
    var placeholderHeight: Double = 260
    let onPhotos: () -> Void
    let onFiles: () -> Void
    let onCardOrDrive: () -> Void
    let onSamples: () -> Void

    static let title = "Your library is empty"
    static let detail =
        "Kromora copies the photos you import, so the originals in Photos or Files stay as they are."
    static var samplesTitle: String { "Try \(StarterSampleLibrary.urls.count) sample photos" }

    var body: some View {
        GeometryReader { geometry in
            // A short window scrolls rather than crowding out the actions.
            ScrollView {
                VStack(spacing: 0) {
                    if geometry.size.height > placeholderHeight * 2 {
                        placeholders
                    }
                    message
                    Spacer(minLength: 24)
                    actions
                }
                .frame(minHeight: geometry.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private var placeholders: some View {
        VStack(spacing: 2) {
            ForEach(0..<2, id: \.self) { _ in
                HStack(spacing: 2) {
                    ForEach(0..<3, id: \.self) { _ in
                        Rectangle().fill(Color.primary.opacity(0.05))
                    }
                }
            }
        }
        .frame(height: placeholderHeight)
        .accessibilityHidden(true)
    }

    private var message: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(Self.title)
                .font(.title2.weight(.bold))
                .accessibilityAddTraits(.isHeader)
            Text(Self.detail)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(maxWidth: contentWidth)
        .padding(.horizontal, 24)
        .padding(.top, 32)
    }

    private var actions: some View {
        VStack(spacing: 10) {
            Button(action: onPhotos) {
                Label("Import from Photos", systemImage: "photo.on.rectangle")
            }
            .buttonStyle(FirstRunButtonStyle(isProminent: true))
            HStack(spacing: 10) {
                Button(action: onFiles) { Label("From Files", systemImage: "folder") }
                Button(action: onCardOrDrive) { Label("Card or Drive", systemImage: "sdcard") }
            }
            .buttonStyle(FirstRunButtonStyle())
            Button(action: onSamples) {
                Text(Self.samplesTitle)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .disabled(!canImport)
        .frame(maxWidth: contentWidth)
        .padding(.horizontal, 24)
        .padding(.bottom, 24)
    }
}
