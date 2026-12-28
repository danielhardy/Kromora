import SwiftUI

/// Adjustment content shared by wide editor shells. Navigation remains with the caller.
struct EditorAdjustmentPanel<Sampling: View>: View {
    enum Group: String { case light, color, effects }

    let viewModel: AppViewModel
    let group: Group
    @Binding var selection: String
    let showDetails: () -> Void
    @ViewBuilder var sampling: Sampling

    private var controls: [AdjustmentValue] {
        switch group {
        case .light: AdjustmentValue.lightControls(in: viewModel)
        case .color: AdjustmentValue.colorControls(in: viewModel)
        case .effects: AdjustmentValue.effectsControls(in: viewModel)
        }
    }

    var body: some View {
        EditorAutoStatus(viewModel: viewModel)
        sampling
        EditorValueList(controls: controls, selection: $selection) {
            if group == .light { EditorAutoAction(viewModel: viewModel) }
            if group == .color { EditorWhiteBalanceActions(viewModel: viewModel) }
        } trailing: {
            if group == .light {
                EditorResetLightAction(viewModel: viewModel)
            } else if group == .color {
                EditorResetColorAction(viewModel: viewModel)
            } else {
                Button("More", action: showDetails)
                    .frame(minHeight: 44)
                    .tint(KromoraTheme.primaryAccent)
                    .accessibilityIdentifier("editor-more-\(group.rawValue)")
            }
        }
    }
}

/// The wide editor's scrollable panel. Callers supply the active tool's content and information
/// action, keeping navigation and platform-specific sheets in the application shell.
struct EditorSidePanel<Content: View>: View {
    let histogram: HistogramData?
    let isHistogramLoading: Bool
    let showInformation: () -> Void
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                EditorHistogram(histogram: histogram, isLoading: isHistogramLoading,
                                showInformation: showInformation)
                    .frame(height: 84)
                content
            }
            .padding(.horizontal, 12)
        }
    }
}

/// A compact presentation of the current render; the action opens the full information view.
struct EditorHistogram: View {
    let histogram: HistogramData?
    let isLoading: Bool
    let showInformation: () -> Void

    var body: some View {
        Button(action: showInformation) {
            Group {
                if let histogram {
                    HistogramChart(data: histogram, channel: .rgb)
                } else if isLoading {
                    ProgressView()
                } else {
                    Image(systemName: "chart.bar.xaxis")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Photo information")
    }
}
