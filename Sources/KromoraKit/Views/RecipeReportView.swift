import SwiftUI
import Charts

/// Compact analysis card shown after a successful recipe derivation.
/// Tone curve chart + stat badges + camera info from EXIF.
struct RecipeReportView: View {
    let report: RecipeReport

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Analysis")
                .font(.headline)

            toneCurveChart
                .frame(height: 130)

            statRow

            if report.hasLowCoverage {
                Label(
                    "Low coverage: this Look only reflects the colors in the photo. Other colors fade toward neutral.",
                    systemImage: "info.circle"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            if let cam = report.cameraInfo, !cam.make.isEmpty || !cam.model.isEmpty {
                Divider()
                cameraInfoRow(cam)
            }
        }
    }

    // MARK: - Tone curve

    private var toneCurveChart: some View {
        Chart {
            // Identity reference line (two explicit endpoints — Charts' ForEach
            // overload requires Identifiable, so a Range<Int> won't work)
            LineMark(
                x: .value("In", Float(0)),
                y: .value("Out", Float(0)),
                series: .value("Series", "identity")
            )
            .foregroundStyle(.secondary.opacity(0.6))
            .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
            LineMark(
                x: .value("In", Float(1)),
                y: .value("Out", Float(1)),
                series: .value("Series", "identity")
            )
            .foregroundStyle(.secondary.opacity(0.6))
            .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))

            ForEach(Array(report.toneCurve.enumerated()), id: \.offset) { _, point in
                LineMark(
                    x: .value("In", point.input),
                    y: .value("R", point.outputR),
                    series: .value("Series", "R")
                )
                .foregroundStyle(.red)
                .interpolationMethod(.monotone)
            }
            ForEach(Array(report.toneCurve.enumerated()), id: \.offset) { _, point in
                LineMark(
                    x: .value("In", point.input),
                    y: .value("G", point.outputG),
                    series: .value("Series", "G")
                )
                .foregroundStyle(.green)
                .interpolationMethod(.monotone)
            }
            ForEach(Array(report.toneCurve.enumerated()), id: \.offset) { _, point in
                LineMark(
                    x: .value("In", point.input),
                    y: .value("B", point.outputB),
                    series: .value("Series", "B")
                )
                .foregroundStyle(.blue)
                .interpolationMethod(.monotone)
            }
        }
        .chartXScale(domain: 0...1)
        .chartYScale(domain: 0...1)
        .chartXAxis {
            AxisMarks(values: [0, 0.25, 0.5, 0.75, 1.0]) { _ in
                AxisGridLine().foregroundStyle(.secondary.opacity(0.25))
                AxisTick()
                AxisValueLabel()
            }
        }
        .chartYAxis {
            AxisMarks(values: [0, 0.25, 0.5, 0.75, 1.0]) { _ in
                AxisGridLine().foregroundStyle(.secondary.opacity(0.25))
                AxisTick()
                AxisValueLabel()
            }
        }
        .chartLegend(.hidden)
    }

    // MARK: - Stat badges

    private var statRow: some View {
        HStack(spacing: 10) {
            StatBadge(
                label: "Saturation",
                value: String(format: "%.2f×", report.saturationRatio),
                tint: .orange
            )
            StatBadge(
                label: "Sharpening",
                value: String(format: "%.1f×", report.sharpeningRatio),
                tint: .purple,
                hint: "applied separately, not in Look"
            )
            StatBadge(
                label: "Coverage",
                value: String(format: "%.0f%%", report.cubeCoveragePercent),
                tint: report.hasLowCoverage ? .yellow : .green
            )
            StatBadge(
                label: "Alignment",
                value: String(format: "%.2f", report.alignmentCorrelation),
                tint: report.hasMarginalAlignment ? .yellow : .green,
                hint: "How closely the JPG matches the RAW's frame (1.00 = identical). Derive refuses pairs that do not line up."
            )
            StatBadge(
                label: "Samples",
                value: shortCount(report.sampleCount),
                tint: .blue
            )
        }
    }

    private func shortCount(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return "\(n / 1_000)k" }
        return "\(n)"
    }

    // MARK: - Camera info

    @ViewBuilder
    private func cameraInfoRow(_ cam: RecipeReport.CameraInfo) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("\(cam.make) \(cam.model)")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                if let v = cam.exifContrast    { tag("Contrast: \(v)") }
                if let v = cam.exifSaturation  { tag("Saturation: \(v)") }
                if let v = cam.exifSharpness   { tag("Sharpness: \(v)") }
                if let v = cam.exifWhiteBalance { tag("WB: \(v)") }
                if let v = cam.exifCustomRendered, v != "Normal" { tag(v) }
            }
        }
    }

    private func tag(_ s: String) -> some View {
        Text(s)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 4))
    }
}

// MARK: - Stat badge

private struct StatBadge: View {
    let label: String
    let value: String
    let tint: Color
    var hint: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.system(.body, design: .monospaced).weight(.semibold))
                .foregroundStyle(tint)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
        .help(hint ?? "")
    }
}
