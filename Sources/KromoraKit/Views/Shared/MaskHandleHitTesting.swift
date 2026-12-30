import CoreGraphics

/// Where the gradient handles are on the canvas, and which one a press takes hold of.
struct MaskHandleHitTesting: Sendable {
    /// Reach of the rotation and radial center knobs.
    let knobRadius: CGFloat
    /// Reach of the linear bars and the radial edge handles.
    let guideRadius: CGFloat
    /// Where radial handles overlap, the closest one wins instead of the first by priority.
    let prefersNearest: Bool
    /// A gradient creation drag that ends closer than this to where it began is a stray tap.
    let tapSlop: CGFloat

    static let pointer = MaskHandleHitTesting(
        knobRadius: 16, guideRadius: 14, prefersNearest: false, tapSlop: 0)
    /// 44 pt targets under a finger or Pencil, which overlap on a small gradient.
    static let touch = MaskHandleHitTesting(
        knobRadius: 22, guideRadius: 22, prefersNearest: true, tapSlop: 10)

    static var platform: MaskHandleHitTesting {
        #if os(iOS)
            touch
        #else
            pointer
        #endif
    }

    func isStrayTap(from start: CGPoint, to end: CGPoint) -> Bool {
        Self.distance(start, end) < tapSlop
    }

    // MARK: Linear

    static func linearBarHalfLength(in viewportSize: CGSize) -> CGFloat {
        min(max(viewportSize.width, viewportSize.height) * 0.12, 64)
    }

    static func linearRotationHandle(center: CGPoint, normal: CGPoint) -> CGPoint {
        CGPoint(x: center.x + normal.x * 34, y: center.y + normal.y * 34)
    }

    /// The rotation knob sits on the center bar, so it keeps priority over the bars; among the
    /// bars the nearest wins.
    func linearHandle(
        at point: CGPoint, definition: LinearGradientDefinition, transform: CanvasMaskTransform
    ) -> MaskInteractionState.LinearHandle? {
        guard
            let zero = transform.viewportPoint(forSourceNormalized: definition.zeroStrengthPoint),
            let full = transform.viewportPoint(forSourceNormalized: definition.fullStrengthPoint)
        else { return nil }

        let center = CGPoint(x: (zero.x + full.x) * 0.5, y: (zero.y + full.y) * 0.5)
        let dx = full.x - zero.x
        let dy = full.y - zero.y
        let length = max(hypot(dx, dy), 0.001)
        let normal = CGPoint(x: -dy / length, y: dx / length)
        let halfBarLength = Self.linearBarHalfLength(in: transform.viewportSize)
        let rotation = Self.linearRotationHandle(center: center, normal: normal)
        if Self.distance(point, rotation) <= knobRadius { return .rotation }

        let bars = [
            (MaskInteractionState.LinearHandle.zeroStrength, zero),
            (.center, center),
            (.fullStrength, full),
        ]
        let hits = bars.compactMap {
            handle, bar -> (handle: MaskInteractionState.LinearHandle, distance: CGFloat)? in
            let first = CGPoint(
                x: bar.x - normal.x * halfBarLength, y: bar.y - normal.y * halfBarLength)
            let second = CGPoint(
                x: bar.x + normal.x * halfBarLength, y: bar.y + normal.y * halfBarLength)
            let distance = Self.distanceToSegment(point, first, second)
            return distance <= guideRadius ? (handle, distance) : nil
        }
        return hits.min { $0.distance < $1.distance }?.handle
    }

    // MARK: Radial

    static func radialGuidePoint(
        definition: RadialGradientDefinition, parameter: Double, scale: Double,
        transform: CanvasMaskTransform
    ) -> CGPoint? {
        let sourcePoint = RadialGradientMaskMath.point(
            parameter, horizontalRadius: definition.horizontalRadius * scale,
            verticalRadius: definition.verticalRadius * scale, center: definition.center,
            rotation: definition.rotation, sourceSize: transform.sourceSize)
        return transform.viewportPoint(forSourceNormalized: sourcePoint)
    }

    static func radialRotationHandle(
        definition: RadialGradientDefinition, center: CGPoint, transform: CanvasMaskTransform
    ) -> (top: CGPoint?, handle: CGPoint) {
        let top = radialGuidePoint(
            definition: definition, parameter: -.pi / 2, scale: 1, transform: transform)
        guard let top else {
            return (nil, CGPoint(x: center.x, y: center.y - 30))
        }
        let dx = top.x - center.x
        let dy = top.y - center.y
        let length = max(hypot(dx, dy), 0.001)
        let handle = CGPoint(x: top.x + dx / length * 30, y: top.y + dy / length * 30)
        return (top, handle)
    }

    func radialHandle(
        at point: CGPoint, definition: RadialGradientDefinition, transform: CanvasMaskTransform
    ) -> MaskInteractionState.RadialHandle? {
        guard let center = transform.viewportPoint(forSourceNormalized: definition.center)
        else { return nil }

        typealias Candidate = (
            handle: MaskInteractionState.RadialHandle, point: CGPoint?, radius: CGFloat
        )
        func onEllipse(
            _ handle: MaskInteractionState.RadialHandle, _ parameter: Double, scale: Double = 1
        ) -> Candidate {
            let point = Self.radialGuidePoint(
                definition: definition, parameter: parameter, scale: scale, transform: transform)
            return (handle, point, guideRadius)
        }

        // Listed in priority order, which also settles a tie in distance.
        var candidates: [Candidate] = [
            (
                .rotation,
                Self.radialRotationHandle(
                    definition: definition, center: center, transform: transform
                ).handle,
                knobRadius
            ),
            (.center, center, knobRadius),
            onEllipse(.horizontalRadius, 0),
            onEllipse(.verticalRadius, .pi / 2),
            onEllipse(.horizontalRadius, .pi),
            onEllipse(.verticalRadius, .pi * 1.5),
        ]
        candidates += [Double.pi / 4, .pi * 3 / 4, .pi * 5 / 4, .pi * 7 / 4].map {
            onEllipse(.corner, $0)
        }
        if definition.feather > 0 {
            candidates.append(
                onEllipse(.innerBoundary, 0, scale: max(0, 1 - definition.feather)))
        }

        let hits = candidates.compactMap {
            candidate -> (handle: MaskInteractionState.RadialHandle, distance: CGFloat)? in
            guard let target = candidate.point else { return nil }
            let distance = Self.distance(point, target)
            return distance <= candidate.radius ? (candidate.handle, distance) : nil
        }
        guard prefersNearest else { return hits.first?.handle }
        return hits.min { $0.distance < $1.distance }?.handle
    }

    // MARK: Geometry

    private static func distance(_ lhs: CGPoint, _ rhs: CGPoint) -> CGFloat {
        hypot(lhs.x - rhs.x, lhs.y - rhs.y)
    }

    private static func distanceToSegment(
        _ point: CGPoint, _ start: CGPoint, _ end: CGPoint
    ) -> CGFloat {
        let dx = end.x - start.x
        let dy = end.y - start.y
        let lengthSquared = dx * dx + dy * dy
        guard lengthSquared > 0 else { return distance(point, start) }
        let t = min(
            max(((point.x - start.x) * dx + (point.y - start.y) * dy) / lengthSquared, 0), 1)
        return distance(point, CGPoint(x: start.x + t * dx, y: start.y + t * dy))
    }
}
