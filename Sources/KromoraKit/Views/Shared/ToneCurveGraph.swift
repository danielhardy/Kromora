import SwiftUI

/// The touch tone curve: a square plot over the photo or in a panel, with point handles or region
/// split handles. Over the photo, the scrim, grid and histogram fade while a handle is dragged. Only
/// the drawn curve and its handles take touches, so a swipe anywhere else on the graph reaches
/// whatever scrolls behind it.
struct ToneCurveGraph: View {
    let viewModel: AppViewModel
    @Bindable var state: ToneCurvePanelState
    /// Darkens the photo behind the plot.
    var drawsScrim = false
    var handleDiameter: CGFloat = 20
    var hitDiameter: CGFloat = 44

    @State private var pointDrag = ToneCurveDrag()
    @State private var splitDrag = AdjustmentDrag()
    @State private var splitStart: Double?
    // Gesture state also resets when the system cancels a drag, which reports no end.
    @GestureState private var isDragActive = false
    @GestureState private var isDragMoving = false

    /// Keeps the end handles and split handles inside the graph.
    static let plotInset: CGFloat = 16

    /// Only a moving handle fades the graph, so a tap or an ignored press does not flash it.
    private var isFaded: Bool {
        drawsScrim && isDragMoving && (pointDrag.holdsPoint || splitDrag.isActive)
    }

    private var curve: LightToneCurve { viewModel.document.light.toneCurve(for: state.channel) }
    private var parametric: ParametricToneCurve { viewModel.document.light.parametricCurve }

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            ZStack {
                backdrop
                    .opacity(isFaded ? 0.15 : 1)
                    .accessibilityHidden(true)
                canvas
                    .accessibilityHidden(true)
                Color.clear
                    .contentShape(hitShape(size: size))
                    .gesture(dragGesture(size: size))
                    .accessibilityHidden(true)
                accessibilityHandles(size: size)
            }
            // On the parent of the drag layer: beside the zero-distance drag on one view, the
            // double tap never fires.
            .simultaneousGesture(
                SpatialTapGesture(count: 2)
                    .onEnded { doubleTap(at: $0.location, size: size) })
        }
        .aspectRatio(1, contentMode: .fit)
        // Without a scrim this shape takes no touches, so a panel still scrolls from it.
        .background {
            if drawsScrim {
                // Over the photo it takes every other touch, so the photo never pans or zooms.
                Rectangle().fill(.black.opacity(0.58))
                    .opacity(isFaded ? 0.1 : 1)
            }
        }
        .contentShape(Rectangle())
        .animation(.easeInOut(duration: 0.15), value: isFaded)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            state.showsRegions ? "Tone curve regions" : "\(state.channel.rawValue) tone curve")
        .accessibilityIdentifier("tone-curve-graph")
        // A finished drag has already ended in `onEnded`.
        .onChange(of: isDragActive) { _, active in
            if !active { cancelDrag() }
        }
        .onChange(of: viewModel.activeAssetID) { _, _ in finishDrag() }
        .onDisappear { finishDrag() }
    }

    // MARK: - Geometry

    private func plot(in size: CGSize) -> CGRect {
        CGRect(origin: .zero, size: size).insetBy(dx: Self.plotInset, dy: Self.plotInset)
    }

    private func position(input: Double, output: Double, in size: CGSize) -> CGPoint {
        let plot = plot(in: size)
        return CGPoint(
            x: plot.minX + input * plot.width, y: plot.minY + (1 - output) * plot.height)
    }

    private func splitPosition(_ region: ToneCurveRegion, in size: CGSize) -> CGPoint {
        position(input: parametric[keyPath: region.splitKeyPath], output: 0, in: size)
    }

    private func pointPositions(in size: CGSize) -> [CGPoint] {
        curve.points.map { position(input: $0.input, output: $0.output, in: size) }
    }

    private func drawnCurve(in size: CGSize) -> Path {
        var path = Path()
        let steps = 128
        for index in 0...steps {
            let input = Double(index) / Double(steps)
            let output = state.showsRegions
                ? parametric.value(at: input) : curve.value(at: input)
            let point = position(input: input, output: output, in: size)
            if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        return path
    }

    private func hitShape(size: CGSize) -> Path {
        var path = Path()
        let centers: [CGPoint]
        if state.showsRegions {
            centers = ToneCurveRegion.allCases.map { splitPosition($0, in: size) }
        } else {
            path = drawnCurve(in: size)
                .strokedPath(StrokeStyle(lineWidth: hitDiameter, lineCap: .round))
            centers = pointPositions(in: size)
        }
        for center in centers {
            path.addPath(Path(ellipseIn: CGRect(
                x: center.x - hitDiameter / 2, y: center.y - hitDiameter / 2,
                width: hitDiameter, height: hitDiameter)))
        }
        return path
    }

    // MARK: - Touch

    private func dragGesture(size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .updating($isDragActive) { _, active, _ in active = true }
            .updating($isDragMoving) { value, moving, _ in
                if value.translation != .zero { moving = true }
            }
            .onChanged { value in
                if state.showsRegions {
                    dragSplit(value, size: size)
                } else {
                    dragPoint(value, size: size)
                }
            }
            .onEnded { _ in finishDrag() }
    }

    private func dragPoint(_ value: DragGesture.Value, size: CGSize) {
        let plot = plot(in: size)
        let location = CGPoint(x: value.location.x - plot.minX, y: value.location.y - plot.minY)
        let input = pointDrag.update(
            at: location, translation: value.translation, plotSize: plot.size,
            channel: state.channel, hitRadius: hitDiameter / 2, in: viewModel)
        if let input { state.selectPoint(nearestInput: input, in: curve) }
    }

    private func dragSplit(_ value: DragGesture.Value, size: CGSize) {
        if !splitDrag.isActive {
            state.region = nearestSplit(to: value.startLocation, size: size)
        }
        // A tap selects the band without moving its split.
        guard value.translation != .zero else { return }
        let plot = plot(in: size)
        // Move from where the split was, so the handle does not jump to the touch.
        let start = splitStart ?? parametric[keyPath: state.region.splitKeyPath]
        splitStart = start
        let input = start + Double(value.translation.width / max(plot.width, 1))
        splitDrag.move(splitControl(state.region), to: input)
    }

    private func splitControl(_ region: ToneCurveRegion) -> AdjustmentValue {
        AdjustmentValue.toneSplit(region, in: viewModel)
    }

    private func nearestSplit(to location: CGPoint, size: CGSize) -> ToneCurveRegion {
        ToneCurveRegion.allCases.min {
            abs(splitPosition($0, in: size).x - location.x)
                < abs(splitPosition($1, in: size).x - location.x)
        } ?? state.region
    }

    private func doubleTap(at location: CGPoint, size: CGSize) {
        if state.showsRegions {
            viewModel.resetToneRegionSplit(nearestSplit(to: location, size: size))
            return
        }
        let plot = plot(in: size)
        let inPlot = CGPoint(x: location.x - plot.minX, y: location.y - plot.minY)
        guard let point = curve.nearestHandle(
            to: inPlot, in: plot.size, hitRadius: hitDiameter / 2) else { return }
        viewModel.resetOrDeleteToneCurvePoint(point, channel: state.channel)
        state.selectPoint(nearestInput: point.input, in: curve)
    }

    private func finishDrag() {
        splitStart = nil
        splitDrag.end()
        guard pointDrag.isActive else { return }
        pointDrag.end(in: viewModel)
    }

    private func cancelDrag() {
        splitStart = nil
        splitDrag.cancel()
        guard pointDrag.isActive else { return }
        pointDrag.cancel(in: viewModel)
    }

    // MARK: - Drawing

    private var channelColor: Color {
        state.showsRegions ? KromoraTheme.primaryAccent : state.channel.curveColor
    }

    /// The histogram, grid and identity line, which fade out of the way of a drag.
    private var backdrop: some View {
        let luma = viewModel.info.histogram?.normalized(.luma) ?? []
        return Canvas { context, size in
            let plot = plot(in: size)

            if luma.count > 1 {
                var histogram = Path()
                histogram.move(to: CGPoint(x: plot.minX, y: plot.maxY))
                for (index, value) in luma.enumerated() {
                    histogram.addLine(to: CGPoint(
                        x: plot.minX + CGFloat(index) / CGFloat(luma.count - 1) * plot.width,
                        y: plot.maxY - value * plot.height * 0.5))
                }
                histogram.addLine(to: CGPoint(x: plot.maxX, y: plot.maxY))
                histogram.closeSubpath()
                context.fill(histogram, with: .color(.white.opacity(0.14)))
            }

            var grid = Path(plot)
            for fraction in [0.25, 0.5, 0.75] {
                let x = plot.minX + fraction * plot.width
                let y = plot.minY + fraction * plot.height
                grid.move(to: CGPoint(x: x, y: plot.minY))
                grid.addLine(to: CGPoint(x: x, y: plot.maxY))
                grid.move(to: CGPoint(x: plot.minX, y: y))
                grid.addLine(to: CGPoint(x: plot.maxX, y: y))
            }
            context.stroke(grid, with: .color(.white.opacity(0.22)), lineWidth: 1)

            var identity = Path()
            identity.move(to: CGPoint(x: plot.minX, y: plot.maxY))
            identity.addLine(to: CGPoint(x: plot.maxX, y: plot.minY))
            context.stroke(identity, with: .color(.white.opacity(0.3)), lineWidth: 1)
        }
    }

    private var canvas: some View {
        Canvas { context, size in
            let plot = plot(in: size)

            if state.showsRegions {
                for region in ToneCurveRegion.allCases {
                    let x = splitPosition(region, in: size).x
                    var line = Path()
                    line.move(to: CGPoint(x: x, y: plot.minY))
                    line.addLine(to: CGPoint(x: x, y: plot.maxY))
                    context.stroke(
                        line,
                        with: .color(
                            region == state.region
                                ? KromoraTheme.primaryAccent : .white.opacity(0.5)),
                        lineWidth: 1.5)
                }
            }

            // Keeps the curve readable over a bright photo once the scrim has faded.
            if isFaded {
                context.stroke(
                    drawnCurve(in: size), with: .color(.black.opacity(0.5)),
                    style: StrokeStyle(lineWidth: 4.5))
            }
            context.stroke(
                drawnCurve(in: size), with: .color(channelColor),
                style: StrokeStyle(lineWidth: 2.5))

            if state.showsRegions {
                for region in ToneCurveRegion.allCases {
                    let center = splitPosition(region, in: size)
                    let handle = Path(
                        roundedRect: CGRect(
                            x: center.x - handleDiameter / 2, y: center.y - handleDiameter * 0.6,
                            width: handleDiameter, height: handleDiameter * 1.2),
                        cornerRadius: handleDiameter * 0.3)
                    context.fill(
                        handle,
                        with: .color(
                            region == state.region
                                ? KromoraTheme.primaryAccent : Color(white: 0.34)))
                    context.stroke(handle, with: .color(.white), lineWidth: 1)
                }
            } else {
                let selected = state.selectedPointIndex(count: curve.points.count)
                for (index, center) in pointPositions(in: size).enumerated() {
                    let circle = Path(ellipseIn: CGRect(
                        x: center.x - handleDiameter / 2, y: center.y - handleDiameter / 2,
                        width: handleDiameter, height: handleDiameter))
                    context.fill(
                        circle,
                        with: .color(index == selected ? channelColor : .black.opacity(0.35)))
                    context.stroke(
                        circle, with: .color(index == selected ? .white : channelColor),
                        lineWidth: 2)
                }
            }
        }
    }

    // MARK: - VoiceOver

    @ViewBuilder
    private func accessibilityHandles(size: CGSize) -> some View {
        if state.showsRegions {
            ForEach(ToneCurveRegion.allCases) { region in
                let split = splitControl(region)
                Color.clear
                    .frame(width: hitDiameter, height: hitDiameter)
                    .accessibilityElement()
                    .accessibilityLabel(region.splitTitle)
                    .accessibilityValue(split.readout)
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: split.adjust(increment: true)
                        case .decrement: split.adjust(increment: false)
                        @unknown default: break
                        }
                    }
                    .accessibilityAction { state.region = region }
                    .position(splitPosition(region, in: size))
                    .allowsHitTesting(false)
            }
        } else {
            ForEach(Array(curve.points.enumerated()), id: \.offset) { index, point in
                Color.clear
                    .frame(width: hitDiameter, height: hitDiameter)
                    .accessibilityElement()
                    .accessibilityAddTraits(.isButton)
                    .accessibilityLabel("Tone curve point")
                    .accessibilityValue(
                        String(format: "Input %.2f, output %.2f", point.input, point.output))
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: nudge(point, by: 0.01)
                        case .decrement: nudge(point, by: -0.01)
                        @unknown default: break
                        }
                    }
                    .accessibilityAction { state.pointIndex = index }
                    .position(position(input: point.input, output: point.output, in: size))
                    .allowsHitTesting(false)
            }
        }
    }

    private func nudge(_ point: LightCurvePoint, by step: Double) {
        viewModel.setToneCurvePoint(
            point, output: min(max(point.output + step, 0), 1), channel: state.channel)
    }
}

extension ToneCurveChannel {
    /// Master keeps the app accent; the color channels draw in their own hue.
    var curveColor: Color {
        switch self {
        case .master: KromoraTheme.primaryAccent
        case .red: .red
        case .green: .green
        case .blue: .blue
        }
    }
}
