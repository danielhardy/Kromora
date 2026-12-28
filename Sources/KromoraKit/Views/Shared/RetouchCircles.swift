import SwiftUI

/// Where one spot or eye sits on the photo.
struct RetouchCircle: Identifiable, Equatable {
    enum Kind: Equatable { case heal, clone, eye }

    let id: UUID
    /// Counted from one, in the order the fixes were made.
    let number: Int
    let kind: Kind
    let isVisible: Bool
    let isSelected: Bool
    /// The outline in viewport points.
    let outline: [CGPoint]
    let center: CGPoint
    /// The selected spot's source.
    let sourceCenter: CGPoint?
    let sourceOutline: [CGPoint]

    var name: String {
        switch kind {
        case .heal: "Heal spot \(number)"
        case .clone: "Clone spot \(number)"
        case .eye: "Eye \(number)"
        }
    }

    var state: String {
        [isVisible ? nil : "Hidden", isSelected ? "Selected" : nil]
            .compactMap { $0 }.joined(separator: ", ")
    }

    var bounds: CGRect {
        outline.reduce(CGRect(origin: center, size: .zero)) {
            $0.union(CGRect(origin: $1, size: .zero))
        }
    }
}

/// Maps the recipe's source-normalized circles onto the canvas.
@MainActor
struct RetouchCircleGeometry {
    let sourceSize: CGSize
    let mapping: GeometryPointMapping
    let navigation: CanvasNavigation
    let viewportSize: CGSize
    let backingScale: CGFloat

    /// Small fixes still need a circle a person can see and find.
    static let minimumRadius: CGFloat = 9
    private static let outlinePoints = 40

    func viewport(_ point: CGPoint) -> CGPoint? {
        mapping.viewportPoint(
            forRetouchPoint: point, navigation: navigation, viewportSize: viewportSize,
            backingScale: backingScale)
    }

    func source(_ point: CGPoint) -> CGPoint? {
        mapping.retouchPoint(
            forViewport: point, navigation: navigation, viewportSize: viewportSize,
            backingScale: backingScale)
    }

    /// An ellipse whose radii are fractions of the source width and height, so it follows rotation,
    /// crop and perspective.
    func outline(center: CGPoint, radiusX: Double, radiusY: Double) -> [CGPoint] {
        guard let middle = viewport(center) else { return [] }
        let points = (0..<Self.outlinePoints).compactMap { step -> CGPoint? in
            let angle = Double(step) / Double(Self.outlinePoints) * 2 * .pi
            return viewport(
                CGPoint(x: center.x + cos(angle) * radiusX, y: center.y + sin(angle) * radiusY))
        }
        let reach = points.map { hypot($0.x - middle.x, $0.y - middle.y) }.max() ?? 0
        guard reach > 0, reach < Self.minimumRadius else { return points }
        let scale = Self.minimumRadius / reach
        return points.map {
            CGPoint(x: middle.x + ($0.x - middle.x) * scale, y: middle.y + ($0.y - middle.y) * scale)
        }
    }

    /// A spot's radius is a fraction of the shorter source side.
    func outline(center: CGPoint, radius: Double) -> [CGPoint] {
        let short = min(sourceSize.width, sourceSize.height)
        return outline(
            center: center, radiusX: radius * short / max(sourceSize.width, 1),
            radiusY: radius * short / max(sourceSize.height, 1))
    }

    /// The circles of the active tool, with drags in flight shown where they would land.
    func circles(settings: RetouchSettings, state: RetouchInteractionState) -> [RetouchCircle] {
        if state.editsEyes {
            return settings.eyes.enumerated().compactMap { index, eye in
                let selected = state.selectedEyeID == eye.id
                let position = selected ? state.draftEyeCenter ?? eye.center : eye.center
                guard let center = viewport(position) else { return nil }
                return RetouchCircle(
                    id: eye.id, number: index + 1, kind: .eye, isVisible: eye.isVisible,
                    isSelected: selected,
                    outline: outline(center: position, radiusX: eye.radiusX, radiusY: eye.radiusY),
                    center: center, sourceCenter: nil, sourceOutline: [])
            }
        }
        return settings.spots.enumerated().compactMap { index, spot in
            let selected = state.selectedSpotID == spot.id
            var position = spot.region.samples.first?.point
            var offset = spot.source?.offset
            if selected, case .destination? = state.activeHandle,
                let moved = state.draftSamples.first?.point
            {
                // A manual source keeps its place while the spot moves.
                if case .manual(let kept)? = spot.source, let start = position {
                    offset = CGVector(
                        dx: kept.dx + start.x - moved.x, dy: kept.dy + start.y - moved.y)
                }
                position = moved
            }
            if selected, let draft = state.draftSourceOffset { offset = draft }
            guard let position, let center = viewport(position) else { return nil }
            let sourcePoint = selected
                ? offset.map { CGPoint(x: position.x + $0.dx, y: position.y + $0.dy) } : nil
            return RetouchCircle(
                id: spot.id, number: index + 1, kind: spot.mode == .clone ? .clone : .heal,
                isVisible: spot.isVisible, isSelected: selected,
                outline: outline(center: position, radius: spot.region.radius), center: center,
                sourceCenter: sourcePoint.flatMap(viewport),
                sourceOutline: sourcePoint.map {
                    outline(center: $0, radius: spot.region.radius)
                } ?? [])
        }
    }
}

/// The circles over the photo, each a VoiceOver element. Touches belong to the surface below.
struct RetouchCircles: View {
    let viewModel: AppViewModel
    let geometry: RetouchCircleGeometry

    private var workflow: RetouchWorkflowCoordinator { viewModel.retouchWorkflow }

    var body: some View {
        let state = viewModel.retouchInteractionState
        let circles = geometry.circles(settings: viewModel.document.retouch, state: state)
        ZStack(alignment: .topLeading) {
            Canvas { context, _ in
                draw(circles, state: state, in: &context)
            }
            .accessibilityHidden(true)
            ForEach(circles) { circle in
                element(circle)
            }
        }
        .frame(width: geometry.viewportSize.width, height: geometry.viewportSize.height)
        .allowsHitTesting(false)
    }

    private func draw(
        _ circles: [RetouchCircle], state: RetouchInteractionState, in context: inout GraphicsContext
    ) {
        func path(_ points: [CGPoint], closed: Bool = true) -> Path {
            var path = Path()
            path.addLines(points)
            if closed { path.closeSubpath() }
            return path
        }
        // The stroke being painted.
        if case .create? = state.activeHandle, let first = state.draftSamples.first {
            let outline = geometry.outline(center: first.point, radius: state.draftRadius)
            context.fill(path(outline), with: .color(.white.opacity(0.22)))
            context.stroke(path(outline), with: .color(.white), lineWidth: 1.5)
            if state.draftSamples.count > 1, let left = outline.map(\.x).min(),
                let right = outline.map(\.x).max()
            {
                context.stroke(
                    path(state.draftSamples.compactMap { geometry.viewport($0.point) }, closed: false),
                    with: .color(.white.opacity(0.6)),
                    style: StrokeStyle(lineWidth: right - left, lineCap: .round, lineJoin: .round))
            }
        }
        let shows: (RetouchCircle) -> Bool = { circle in
            switch state.overlayPolicy {
            case .auto, .always: true
            case .selected: circle.isSelected
            case .never: false
            }
        }
        for circle in circles where shows(circle) {
            let color: Color = circle.isSelected ? KromoraTheme.primaryAccent : .white
            var layer = context
            layer.opacity = circle.isVisible ? 1 : 0.45
            layer.addFilter(.shadow(color: .black.opacity(0.6), radius: 1.5))
            layer.stroke(
                path(circle.outline), with: .color(color),
                style: StrokeStyle(lineWidth: 2, dash: circle.isVisible ? [] : [2, 3]))
            if let source = circle.sourceCenter {
                let radius = circle.bounds.width / 2
                let distance = hypot(source.x - circle.center.x, source.y - circle.center.y)
                if distance > 2 * radius {
                    let unit = CGVector(
                        dx: (source.x - circle.center.x) / distance,
                        dy: (source.y - circle.center.y) / distance)
                    layer.stroke(
                        path(
                            [
                                CGPoint(
                                    x: circle.center.x + unit.dx * radius,
                                    y: circle.center.y + unit.dy * radius),
                                CGPoint(
                                    x: source.x - unit.dx * radius, y: source.y - unit.dy * radius),
                            ], closed: false), with: .color(.white), lineWidth: 1.5)
                }
                layer.stroke(
                    path(circle.sourceOutline), with: .color(.white),
                    style: StrokeStyle(lineWidth: 2, dash: [5, 4]))
            }
            if state.solvingSpotIDs.contains(circle.id) {
                var spinner = Path()
                spinner.addArc(
                    center: circle.center, radius: circle.bounds.width / 2 + 5,
                    startAngle: .degrees(-55), endAngle: .degrees(230), clockwise: false)
                layer.stroke(spinner, with: .color(.white), lineWidth: 2)
            }
        }
    }

    private func element(_ circle: RetouchCircle) -> some View {
        let bounds = circle.bounds
        return Color.clear
            .frame(width: max(44, bounds.width), height: max(44, bounds.height))
            .accessibilityElement()
            .accessibilityLabel(circle.name)
            .accessibilityValue(circle.state)
            .accessibilityAddTraits(circle.isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityIdentifier(
                "retouch-circle-\(circle.kind == .eye ? "eye" : "spot")-\(circle.number)")
            .accessibilityAction { select(circle) }
            .accessibilityActions {
                Button("Move Left") { move(circle, -1, 0) }
                Button("Move Up") { move(circle, 0, -1) }
                Button("Move Down") { move(circle, 0, 1) }
                Button("Move Right") { move(circle, 1, 0) }
                if circle.kind != .eye {
                    Button("Move Source Left") { moveSource(circle, -1, 0) }
                    Button("Move Source Up") { moveSource(circle, 0, -1) }
                    Button("Move Source Down") { moveSource(circle, 0, 1) }
                    Button("Move Source Right") { moveSource(circle, 1, 0) }
                }
                Button("Delete") {
                    select(circle)
                    workflow.deleteSelectedItem()
                }
            }
            // Positioned last, so the element keeps the circle's frame rather than the canvas's.
            .position(x: bounds.midX, y: bounds.midY)
    }

    private func select(_ circle: RetouchCircle) {
        if circle.kind == .eye {
            workflow.selectEye(circle.id)
        } else {
            viewModel.retouchInteractionState.select(circle.id)
        }
    }

    private func move(_ circle: RetouchCircle, _ dx: Int, _ dy: Int) {
        select(circle)
        if circle.kind == .eye {
            workflow.nudgeSelectedEye(dx: dx, dy: dy)
        } else {
            workflow.nudgeSelectedSpot(dx: dx, dy: dy)
        }
    }

    private func moveSource(_ circle: RetouchCircle, _ dx: Int, _ dy: Int) {
        select(circle)
        workflow.nudgeSelectedSource(dx: dx, dy: dy)
    }
}

/// Tells a tap from a drag, so choosing a circle never moves it.
struct RetouchTouchStroke {
    static let slop: CGFloat = 4
    private var start: CGPoint?
    private var isDragging = false

    mutating func begin(at point: CGPoint) {
        start = point
        isDragging = false
    }

    /// True once the touch has moved far enough to be a drag, and from then on.
    mutating func drags(to point: CGPoint) -> Bool {
        guard let start else { return false }
        if hypot(point.x - start.x, point.y - start.y) > Self.slop { isDragging = true }
        return isDragging
    }
}
