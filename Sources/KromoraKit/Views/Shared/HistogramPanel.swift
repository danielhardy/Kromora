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

/// The histogram's pure rules.
enum HistogramPanelText {
    /// The mode to plot: the chosen one while the host still offers it.
    nonisolated static func mode(
        _ selection: HistogramChart.Mode, offeredIn modes: [HistogramChart.Mode]
    ) -> HistogramChart.Mode {
        modes.contains(selection) ? selection : modes.first ?? .rgb
    }

    /// A compact percentage; a nonzero share below the displayed precision reads "<0.01%".
    nonisolated static func clippingPercent(_ fraction: Double) -> String {
        let clamped = min(1, max(0, fraction))
        if clamped > 0, clamped < 0.0001 { return "<0.01%" }
        return clamped.formatted(.percent.precision(.fractionLength(0...2)))
    }
}

/// The histogram surface shared by the Mac Info panel and the mobile editor. The host chooses the
/// style, the modes it offers, the plot height and whether the clipping shares are shown.
struct HistogramPanel<Accessory: View>: View {
    enum Style {
        /// The mobile card: a rounded plot, with the clipping shares above it.
        case card
        /// The Mac inspector: a titled header over an edge-to-edge chart and its mode tabs.
        case inspector
    }

    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    var style = Style.card
    let data: HistogramData?
    let isLoading: Bool
    var errorMessage = "Histogram unavailable"
    var modes: [HistogramChart.Mode] = [.rgb]
    /// The host owns the choice, so it survives the panel leaving the hierarchy.
    var selection: Binding<HistogramChart.Mode> = .constant(.rgb)
    let height: CGFloat
    var showsClipping = false
    /// Trails the inspector header.
    @ViewBuilder var accessory: () -> Accessory

    var body: some View {
        switch style {
        case .card: card
        case .inspector: inspector
        }
    }

    private var card: some View {
        VStack(spacing: 4) {
            if showsClipping, let data {
                HStack {
                    clippingShare(
                        data.clippedShadowsFraction, "moon.fill",
                        description: { "Shadows clipped: \($0)" })
                    Spacer()
                    clippingShare(
                        data.clippedHighlightsFraction, "sun.max.fill",
                        description: { "Highlights clipped: \($0)" })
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
                modeSelector
                    .background(KromoraTheme.analysisBackground)
            }
        }
    }

    private var inspector: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                InspectorHeading(title: "Histogram", level: .section)
                    .lineLimit(1)
                    .fixedSize()
                Spacer(minLength: 4)
                if showsClipping, let data {
                    inspectorClippingShare(
                        data.clippedHighlightsFraction, "sun.max.fill", tint: .orange,
                        meaning: "of pixels clipped to pure white (highlight clipping)")
                    inspectorClippingShare(
                        data.clippedShadowsFraction, "moon.fill", tint: .cyan,
                        meaning: "of pixels crushed to pure black (crushed shadows)")
                }
                // The percentages above matter more than this label, so it is what gives way when
                // the inspector is narrow.
                accessory()
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)

            VStack(spacing: 0) {
                plot
                    .frame(height: height)
                    .frame(maxWidth: .infinity)

                if modes.count > 1 { modeSelector }
            }
            // Keep the plot and its mode tabs on one edge-to-edge chart surface.
            .background(KromoraTheme.analysisBackground)
            .overlay(Rectangle().stroke(KromoraTheme.analysisBorder, lineWidth: 1))
        }
    }

    @ViewBuilder
    private var plot: some View {
        if let data {
            // Curve modes morph through `HistogramChart.animatableData`; sample-based scopes have no
            // point correspondence between photos, so a new photo's samples crossfade in instead.
            let channel = HistogramPanelText.mode(selection.wrappedValue, offeredIn: modes)
            ZStack {
                chart(data, channel: channel)
                    .id(channel.isSampleBased ? data.sampleIdentity : 0)
                    .transition(.opacity)
            }
            .animation(
                accessibilityReduceMotion ? nil : .easeInOut(duration: 0.45),
                value: data
            )
        } else if isLoading {
            ProgressView().controlSize(style == .inspector ? .small : .regular)
        } else {
            Text(errorMessage)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(style == .inspector ? 12 : 8)
        }
    }

    @ViewBuilder
    private func chart(_ data: HistogramData, channel: HistogramChart.Mode) -> some View {
        let chart = HistogramChart(data: data, channel: channel)
        if style == .card {
            chart
                .accessibilityElement()
                .accessibilityLabel("Current photo color histogram")
        } else {
            chart
        }
    }

    private var modeSelector: some View {
        HStack(spacing: 0) {
            ForEach(modes, id: \.self) { mode in
                let isSelected = HistogramPanelText.mode(selection.wrappedValue, offeredIn: modes) == mode
                Button {
                    selection.wrappedValue = mode
                } label: {
                    Text(mode.title)
                        .font(.system(.caption2, design: .monospaced))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                        .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                        .frame(maxWidth: .infinity, minHeight: 32)
                        .contentShape(Rectangle())
                        .background {
                            if isSelected {
                                KromoraTheme.primaryAccent.opacity(0.2)
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Histogram \(mode.accessibilityName)")
                .accessibilityValue(isSelected ? "Selected" : "Not selected")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .help("Show \(mode.accessibilityName) histogram")
                .overlay(alignment: .trailing) {
                    if mode != modes.last {
                        Rectangle()
                            .fill(KromoraTheme.analysisBorder)
                            .frame(width: 1)
                    }
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Histogram mode")
        .overlay(alignment: .top) {
            Rectangle()
                .fill(KromoraTheme.analysisBorder)
                .frame(height: 1)
        }
    }

    /// A share that never wraps, with its meaning in the tooltip and the accessibility label.
    private func inspectorClippingShare(
        _ fraction: Double, _ symbol: String, tint: Color, meaning: String
    ) -> some View {
        let described = "\(HistogramPanelText.clippingPercent(fraction)) \(meaning)"
        return clippingShare(fraction, symbol, description: { _ in described })
            .lineLimit(1)
            .fixedSize()
            .layoutPriority(1)
            .foregroundStyle(fraction > 0 ? tint : .secondary)
            .help(described)
    }

    private func clippingShare(
        _ fraction: Double, _ symbol: String, description: (String) -> String
    ) -> some View {
        let text = HistogramPanelText.clippingPercent(fraction)
        return Label(text, systemImage: symbol)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(description(text))
    }
}

extension HistogramPanel where Accessory == EmptyView {
    init(
        data: HistogramData?, isLoading: Bool, errorMessage: String = "Histogram unavailable",
        modes: [HistogramChart.Mode] = [.rgb], height: CGFloat, showsClipping: Bool = false
    ) {
        self.init(
            data: data, isLoading: isLoading, errorMessage: errorMessage, modes: modes,
            height: height, showsClipping: showsClipping, accessory: { EmptyView() })
    }
}
