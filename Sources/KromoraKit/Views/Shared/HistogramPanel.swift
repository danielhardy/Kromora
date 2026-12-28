import SwiftUI

/// Whether a shell with its own histogram surfaces needs the histogram computed. The view model
/// applies the crop rule itself.
struct HistogramDemand: Equatable {
    /// The editor keeps a histogram in its header or panel.
    var showsEditor: Bool
    var showsInformation: Bool
    var isInBackground: Bool

    var isVisible: Bool { (showsEditor || showsInformation) && !isInBackground }
}

/// The histogram surface. The host chooses the modes it offers, the plot height and whether the
/// clipping shares are shown.
struct HistogramPanel: View {
    let data: HistogramData?
    let isLoading: Bool
    var errorMessage: String?
    var modes: [HistogramChart.Mode] = [.rgb]
    let height: CGFloat
    var showsClipping = false
    @State private var selection: HistogramChart.Mode = .rgb

    /// The mode to plot: the chosen one while the host still offers it.
    nonisolated static func mode(
        _ selection: HistogramChart.Mode, offeredIn modes: [HistogramChart.Mode]
    ) -> HistogramChart.Mode {
        modes.contains(selection) ? selection : modes.first ?? .rgb
    }

    /// A compact percentage; a nonzero share below the displayed precision reads "<0.01%".
    nonisolated static func clippingPercentText(_ fraction: Double) -> String {
        let clamped = min(1, max(0, fraction))
        if clamped > 0, clamped < 0.0001 { return "<0.01%" }
        return clamped.formatted(.percent.precision(.fractionLength(0...2)))
    }

    var body: some View {
        VStack(spacing: 4) {
            if showsClipping, let data {
                HStack {
                    clipping(data.clippedShadowsFraction, "Shadows clipped", "moon.fill")
                    Spacer()
                    clipping(data.clippedHighlightsFraction, "Highlights clipped", "sun.max.fill")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            plot
                .frame(maxWidth: .infinity)
                .frame(height: height)
                .background(.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 8))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            if modes.count > 1 {
                Picker("Histogram mode", selection: $selection) {
                    ForEach(modes, id: \.self) { mode in
                        Text(mode.title).accessibilityLabel(mode.accessibilityName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
        }
    }

    @ViewBuilder
    private var plot: some View {
        if let data {
            HistogramChart(data: data, channel: Self.mode(selection, offeredIn: modes))
                .accessibilityElement()
                .accessibilityLabel("Current photo color histogram")
        } else if isLoading {
            ProgressView()
        } else if let errorMessage {
            Text(errorMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(8)
        } else {
            Image(systemName: "chart.bar.xaxis")
                .foregroundStyle(.secondary)
                .accessibilityLabel("Histogram unavailable")
        }
    }

    private func clipping(_ fraction: Double, _ meaning: String, _ symbol: String) -> some View {
        let text = Self.clippingPercentText(fraction)
        return Label(text, systemImage: symbol)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(meaning): \(text)")
    }
}
