import SwiftUI

// MARK: - Histogram chart

/// Canvas-drawn histogram. RGB mode overlays the three channels with additive
/// blending (overlaps brighten toward white, the classic look); single-channel
/// and luma modes draw one filled curve.
struct HistogramChart: View, @MainActor Animatable {
    enum Mode: Hashable, CaseIterable {
        case rgb, luma, red, green, blue, waveform, parade, vectorscope

        var title: String {
            switch self {
            case .rgb: "RGB"
            case .luma: "Luma"
            case .red: "R"
            case .green: "G"
            case .blue: "B"
            case .waveform: "W"
            case .parade: "P"
            case .vectorscope: "V"
            }
        }

        var isSampleBased: Bool {
            switch self {
            case .waveform, .parade, .vectorscope: true
            case .rgb, .luma, .red, .green, .blue: false
            }
        }

        var accessibilityName: String {
            switch self {
            case .rgb: "RGB"
            case .luma: "Luma"
            case .red: "Red"
            case .green: "Green"
            case .blue: "Blue"
            case .waveform: "Waveform"
            case .parade: "Parade"
            case .vectorscope: "Vectorscope"
            }
        }
    }

    let data: HistogramData
    let channel: Mode
    /// The in-flight interpolated bins. SwiftUI writes intermediate values through `animatableData`,
    /// and `body` plots this stored value directly so every animation frame draws what was set.
    private var plot: HistogramPlotValues

    init(data: HistogramData, channel: Mode) {
        self.data = data
        self.channel = channel
        plot = HistogramPlotValues(data: data)
    }

    var animatableData: HistogramPlotValues {
        get { plot }
        set { plot = newValue }
    }

    var body: some View {
        let values = plot
        Canvas { context, size in
            switch channel {
            case .rgb:
                fill(values.red, Color.red, in: context, size: size, blend: .plusLighter)
                fill(values.green, Color.green, in: context, size: size, blend: .plusLighter)
                fill(values.blue, Color.blue, in: context, size: size, blend: .plusLighter)
            case .luma:
                fill(
                    values.luma, Color.white.opacity(0.85), in: context, size: size, blend: .normal)
            case .red:
                fill(values.red, Color.red, in: context, size: size, blend: .normal)
            case .green:
                fill(values.green, Color.green, in: context, size: size, blend: .normal)
            case .blue:
                fill(values.blue, Color.blue, in: context, size: size, blend: .normal)
            case .waveform:
                drawWaveform(in: context, size: size, channels: [.white])
            case .parade:
                for (index, color) in [Color.red, .green, .blue].enumerated() {
                    var pane = context
                    pane.translateBy(x: CGFloat(index) * size.width / 3, y: 0)
                    drawWaveform(
                        in: pane, size: CGSize(width: size.width / 3, height: size.height),
                        channels: [color], channelIndex: index)
                }
            case .vectorscope:
                drawVectorscope(in: context, size: size)
            }
        }
    }

    private func drawWaveform(
        in context: GraphicsContext, size: CGSize, channels: [Color], channelIndex: Int? = nil
    ) {
        guard data.sampleWidth > 0, data.sampleHeight > 0,
            data.samples.count >= data.sampleWidth * data.sampleHeight * 3
        else { return }
        var points = Path()
        for y in 0..<data.sampleHeight {
            for x in 0..<data.sampleWidth {
                let offset = (y * data.sampleWidth + x) * 3
                let red = Double(data.samples[offset])
                let green = Double(data.samples[offset + 1])
                let blue = Double(data.samples[offset + 2])
                let channelValue: Double
                if let channelIndex {
                    channelValue = channelIndex == 0 ? red : (channelIndex == 1 ? green : blue)
                } else {
                    channelValue = 0.2126 * red + 0.7152 * green + 0.0722 * blue
                }
                let level = min(max(channelValue, 0), 1)
                let px = CGFloat(x) / CGFloat(max(1, data.sampleWidth - 1)) * size.width
                let py = size.height * (1 - CGFloat(level))
                points.addEllipse(in: CGRect(x: px, y: py, width: 1.5, height: 1.5))
            }
        }
        context.fill(points, with: .color(channels[0].opacity(0.22)))
        if size.width > 30 {
            var grid = Path()
            for fraction in [0.25, 0.5, 0.75] {
                grid.move(to: CGPoint(x: 0, y: size.height * fraction))
                grid.addLine(to: CGPoint(x: size.width, y: size.height * fraction))
            }
            context.stroke(grid, with: .color(.white.opacity(0.12)), lineWidth: 0.5)
        }
    }

    private func drawVectorscope(in context: GraphicsContext, size: CGSize) {
        guard data.sampleWidth > 0, data.samples.count >= data.sampleWidth * data.sampleHeight * 3
        else { return }
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let radius = min(size.width, size.height) * 0.45
        var grid = Path()
        grid.addEllipse(
            in: CGRect(
                x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
        grid.move(to: CGPoint(x: center.x - radius, y: center.y))
        grid.addLine(to: CGPoint(x: center.x + radius, y: center.y))
        grid.move(to: CGPoint(x: center.x, y: center.y - radius))
        grid.addLine(to: CGPoint(x: center.x, y: center.y + radius))
        context.stroke(grid, with: .color(.white.opacity(0.22)), lineWidth: 0.6)
        var points = Path()
        for offset in stride(from: 0, to: data.sampleWidth * data.sampleHeight * 3, by: 3) {
            let r = min(max(Double(data.samples[offset]), 0), 1)
            let g = min(max(Double(data.samples[offset + 1]), 0), 1)
            let b = min(max(Double(data.samples[offset + 2]), 0), 1)
            let u = (b - (0.299 * r + 0.587 * g + 0.114 * b)) * 0.565
            let v = (r - (0.299 * r + 0.587 * g + 0.114 * b)) * 0.713
            let p = CGPoint(
                x: center.x + CGFloat(u * 2) * radius, y: center.y - CGFloat(v * 2) * radius)
            points.addEllipse(in: CGRect(x: p.x, y: p.y, width: 2, height: 2))
        }
        context.fill(points, with: .color(.cyan.opacity(0.34)))
    }

    private func fill(
        _ norm: [CGFloat],
        _ color: Color,
        in context: GraphicsContext,
        size: CGSize,
        blend: GraphicsContext.BlendMode
    ) {
        guard norm.count > 1 else { return }
        let w = size.width
        let h = size.height
        let step = w / CGFloat(norm.count - 1)

        var path = Path()
        path.move(to: CGPoint(x: 0, y: h))
        for (i, v) in norm.enumerated() {
            let x = CGFloat(i) * step
            let y = h - v * h
            path.addLine(to: CGPoint(x: x, y: y))
        }
        path.addLine(to: CGPoint(x: w, y: h))
        path.closeSubpath()

        var ctx = context
        ctx.blendMode = blend
        ctx.fill(path, with: .color(color.opacity(channel == .rgb ? 0.75 : 0.9)))
    }
}

/// Four fixed-size normalized channels form the chart's animatable value. Keeping the vector in
/// normalized display space makes each transition independent of the source photo's pixel count.
struct HistogramPlotValues: VectorArithmetic {
    private static let binsPerChannel = 256
    private(set) var bins: [CGFloat]

    var red: [CGFloat] { Array(bins[0..<Self.binsPerChannel]) }
    var green: [CGFloat] { Array(bins[Self.binsPerChannel..<(2 * Self.binsPerChannel)]) }
    var blue: [CGFloat] { Array(bins[(2 * Self.binsPerChannel)..<(3 * Self.binsPerChannel)]) }
    var luma: [CGFloat] { Array(bins[(3 * Self.binsPerChannel)..<(4 * Self.binsPerChannel)]) }

    static var zero: HistogramPlotValues {
        HistogramPlotValues(bins: Array(repeating: 0, count: binsPerChannel * 4))
    }

    init(data: HistogramData) {
        bins =
            data.normalized(.red) + data.normalized(.green)
            + data.normalized(.blue) + data.normalized(.luma)
        guard bins.count == Self.binsPerChannel * 4 else {
            bins = Array(repeating: 0, count: Self.binsPerChannel * 4)
            return
        }
    }

    private init(bins: [CGFloat]) {
        self.bins = bins
    }

    static func + (lhs: HistogramPlotValues, rhs: HistogramPlotValues) -> HistogramPlotValues {
        HistogramPlotValues(bins: zip(lhs.bins, rhs.bins).map(+))
    }

    static func - (lhs: HistogramPlotValues, rhs: HistogramPlotValues) -> HistogramPlotValues {
        HistogramPlotValues(bins: zip(lhs.bins, rhs.bins).map(-))
    }

    mutating func scale(by rhs: Double) {
        bins = bins.map { $0 * CGFloat(rhs) }
    }

    var magnitudeSquared: Double {
        bins.reduce(0) { $0 + Double($1 * $1) }
    }
}
