import SwiftUI

/// The exact support report, shown before the user decides to share it or cancel. The platform
/// presents its own share sheet when the model publishes a share request.
struct DiagnosticReportPreview: View {
    let model: DiagnosticReportModel
    var buttonHeight: Double = 44
    let onCancel: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            actions
        }
        .task { await model.generate() }
    }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .generating:
            ProgressView("Preparing report…")
        case .ready(let text):
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(
                        "This is everything the report contains. It has no photos, names or file "
                            + "locations, and nothing is sent unless you share it."
                    )
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    Text(text)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                        .accessibilityIdentifier("diagnostic-report-text")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
        case .failed:
            ContentUnavailableView {
                Label("Couldn’t prepare the report", systemImage: "exclamationmark.triangle")
            } description: {
                Text("Nothing was sent.")
            } actions: {
                Button("Try Again") { Task { await model.generate() } }
            }
        }
    }

    private var actions: some View {
        HStack(spacing: 12) {
            Button(role: .cancel) {
                model.cancel()
                onCancel()
            } label: {
                Text("Cancel").frame(maxWidth: .infinity, minHeight: buttonHeight)
            }
            .buttonStyle(.bordered)
            Button {
                model.requestShare()
            } label: {
                Text("Share report").frame(maxWidth: .infinity, minHeight: buttonHeight)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!isReady)
        }
        .padding()
    }

    private var isReady: Bool {
        if case .ready = model.state { true } else { false }
    }
}
