import SwiftUI

/// The edit rules for tone curve points and parametric regions, shared by the Mac inspector and the
/// touch curve. The views only map their own geometry and gestures onto these.

/// One press or drag on a point curve: a press on a handle holds it, a press on the drawn curve adds
/// a point and holds that, and anywhere else is ignored. However many movements it makes, it is one
/// undo step.
@MainActor
struct ToneCurveDrag {
    private enum State: Equatable {
        case ignored
        case point(input: Double)
    }

    private var state: State?
    private var assetID: PhotoAssetID?
    private var documentAtStart: EditDocument?

    var isActive: Bool { state != nil }
    /// False for a press that missed the curve.
    var holdsPoint: Bool { if case .point = state { true } else { false } }

    /// `location` and `plotSize` are in the plot's coordinates, without the graph's inset.
    /// Returns the input of the held point, or `nil` when the press holds none.
    @discardableResult
    mutating func update(
        at location: CGPoint, translation: CGSize, plotSize: CGSize, channel: ToneCurveChannel,
        hitRadius: CGFloat, in model: AppViewModel
    ) -> Double? {
        if state == .ignored { return nil }
        // A drag still held when the photo changes must not write to the next photo.
        if state != nil, model.activeAssetID != assetID { return nil }
        let coordinate = ToneCurveEditing.coordinate(for: location, in: plotSize)

        if state == nil {
            assetID = model.activeAssetID
            let curve = model.document.light.toneCurve(for: channel)
            if let existing = curve.nearestHandle(to: location, in: plotSize, hitRadius: hitRadius) {
                begin(in: model)
                state = .point(input: existing.input)
            } else {
                // The press must be on the drawn transfer function, and the new point initially
                // samples that function. The first move then applies the pointer's exact output,
                // so a click and a drag share one gesture.
                guard coordinate.input > 0.001, coordinate.input < 0.999,
                      abs(coordinate.output - curve.value(at: coordinate.input)) <= 0.06 else {
                    state = .ignored
                    return nil
                }
                begin(in: model)
                model.addToneCurvePoint(input: coordinate.input, channel: channel)
                state = .point(input: coordinate.input)
            }
        }

        guard case .point(let input) = state else { return nil }
        // The first zero-distance update represents the press itself. Leave a click at the
        // sampled curve value; only a subsequent pointer movement should reposition the point.
        guard translation != .zero else { return input }
        guard let moved = model.moveToneCurvePoint(
            fromInput: input, input: coordinate.input, output: coordinate.output, channel: channel
        ) else { return input }
        state = .point(input: moved)
        return moved
    }

    mutating func end(in model: AppViewModel) {
        if case .point = state { model.endPreviewInteraction() }
        state = nil
        documentAtStart = nil
    }

    /// Puts the starting curve back, for a drag the system cancelled.
    mutating func cancel(in model: AppViewModel) {
        if let documentAtStart, model.activeAssetID == assetID {
            model.restoreLightAfterCancelledDrag(from: documentAtStart)
        }
        end(in: model)
    }

    private mutating func begin(in model: AppViewModel) {
        documentAtStart = model.document
        model.beginPreviewInteraction()
    }
}

enum ToneCurveEditing {
    static func coordinate(for location: CGPoint, in size: CGSize) -> (input: Double, output: Double) {
        let width = max(size.width, 1)
        let height = max(size.height, 1)
        return (
            input: min(max(location.x / width, 0), 1),
            output: min(max(1 - location.y / height, 0), 1)
        )
    }

    /// The values a point's input or output may take between its neighbors.
    static func range(forPointAt index: Int, isInput: Bool, in curve: LightToneCurve)
        -> ClosedRange<Double>
    {
        let points = curve.points
        guard points.indices.contains(index) else { return 0...1 }
        let isFirst = index == 0
        let isLast = index == points.count - 1
        if isInput {
            let lower = isFirst ? 0 : points[index - 1].input + 0.001
            let upper = isLast ? 1 : points[index + 1].input - 0.001
            return lower...max(lower, upper)
        }
        guard curve.isMonotonic else { return 0...1 }
        let lower = isFirst ? 0 : points[index - 1].output
        let upper = isLast ? 1 : points[index + 1].output
        return lower...max(lower, upper)
    }
}

/// The four parametric bands. Each owns an amount and the split handle drawn for it.
enum ToneCurveRegion: String, CaseIterable, Identifiable, Sendable {
    case shadows = "Shadows"
    case darks = "Darks"
    case lights = "Lights"
    case highlights = "Highlights"

    /// The smallest distance between neighboring splits.
    static let splitGap = 0.02

    var id: String { rawValue }

    var splitTitle: String {
        switch self {
        case .shadows: "Shadow split"
        case .darks: "Dark split"
        case .lights: "Light split"
        case .highlights: "Highlight split"
        }
    }

    var amountKeyPath: WritableKeyPath<ParametricToneCurve, Double> {
        switch self {
        case .shadows: \.shadows
        case .darks: \.darks
        case .lights: \.lights
        case .highlights: \.highlights
        }
    }

    var splitKeyPath: WritableKeyPath<ParametricToneCurve, Double> {
        switch self {
        case .shadows: \.shadowSplit
        case .darks: \.darkSplit
        case .lights: \.lightSplit
        case .highlights: \.highlightSplit
        }
    }

    /// `value` held in order between the neighboring splits.
    func boundedSplit(_ value: Double, in curve: ParametricToneCurve) -> Double {
        let gap = Self.splitGap
        return switch self {
        case .shadows: min(max(value, gap), curve.darkSplit - gap)
        case .darks: min(max(value, curve.shadowSplit + gap), curve.lightSplit - gap)
        case .lights: min(max(value, curve.darkSplit + gap), curve.highlightSplit - gap)
        case .highlights: min(max(value, curve.lightSplit + gap), 1 - gap)
        }
    }
}

extension AppViewModel {
    func toneRegionAmountBinding(_ region: ToneCurveRegion) -> Binding<Double> {
        Binding(
            get: { self.document.light.parametricCurve[keyPath: region.amountKeyPath] },
            set: { value in
                self.updateDocument(debounced: true) {
                    $0.light.parametricCurve[keyPath: region.amountKeyPath] = value
                }
            }
        )
    }

    func toneRegionSplitBinding(_ region: ToneCurveRegion) -> Binding<Double> {
        Binding(
            get: { self.document.light.parametricCurve[keyPath: region.splitKeyPath] },
            set: { value in
                self.updateDocument(debounced: true) {
                    let bounded = region.boundedSplit(value, in: $0.light.parametricCurve)
                    $0.light.parametricCurve[keyPath: region.splitKeyPath] = bounded
                }
            }
        )
    }

    func resetToneRegionAmount(_ region: ToneCurveRegion) {
        endUndoGrouping()
        updateDocument { $0.light.parametricCurve[keyPath: region.amountKeyPath] = 0 }
    }

    func resetToneRegionSplit(_ region: ToneCurveRegion) {
        endUndoGrouping()
        updateDocument {
            let neutral = ParametricToneCurve.neutral[keyPath: region.splitKeyPath]
            let bounded = region.boundedSplit(neutral, in: $0.light.parametricCurve)
            $0.light.parametricCurve[keyPath: region.splitKeyPath] = bounded
        }
    }

    /// Removes an interior point as one undo step. Endpoints stay.
    func deleteToneCurvePoint(_ point: LightCurvePoint, channel: ToneCurveChannel) {
        beginPreviewInteraction()
        removeToneCurvePoint(atInput: point.input, channel: channel)
        endPreviewInteraction()
    }

    /// The double click or tap rule: an endpoint returns to its corner, any other point is removed.
    func resetOrDeleteToneCurvePoint(_ point: LightCurvePoint, channel: ToneCurveChannel) {
        let points = document.light.toneCurve(for: channel).points
        guard let index = points.firstIndex(of: point) else { return }
        guard index == 0 || index == points.count - 1 else {
            deleteToneCurvePoint(point, channel: channel)
            return
        }
        let corner: Double = index == 0 ? 0 : 1
        beginPreviewInteraction()
        setToneCurvePoint(point, input: corner, output: corner, channel: channel)
        endPreviewInteraction()
    }
}
