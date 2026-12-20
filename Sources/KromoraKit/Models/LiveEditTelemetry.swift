import Foundation
import QuartzCore

/// Metal command-buffer and drawable timestamps use the Core Animation host-time clock. Keep
/// input/render timestamps in that same clock so pointer-to-presentation latency is meaningful.
enum LiveEditTelemetryClock {
    static var now: TimeInterval { CACurrentMediaTime() }
}

/// One control value as the user produced it. `time` is stamped when the control's action is
/// delivered, before its binding writes the document, so the value age includes that main-actor
/// work rather than starting at coordinator admission.
struct LiveEditAction: Sendable, Equatable {
    let time: TimeInterval
    let value: Double
    var previousValue: Double? = nil
}

/// Carries a control's action from the control to the preview admission it triggers.
///
/// The control wraps its binding write in `performing(value:_:)`. The write runs synchronously on
/// the main actor, so `pending` is non-nil only while that write is in progress and never leaks
/// into a later, unrelated document change.
@MainActor
enum LiveEditControlAction {
    private static var current: LiveEditAction?

    static var pending: LiveEditAction? { current }

    static func performing(value: Double, previousValue: Double? = nil, _ write: () -> Void) {
        let previous = current
        current = LiveEditAction(time: LiveEditTelemetryClock.now, value: value, previousValue: previousValue)
        defer { current = previous }
        write()
    }
}

struct LiveEditMeasurement: Sendable, Equatable {
    let sourceToken: String
    let revision: UInt64
    let quality: RenderQuality
    let renderWidth: Int
    let renderHeight: Int
    let requestedWidth: Int
    let requestedHeight: Int
    var effectiveWidth: Int
    var effectiveHeight: Int
    /// Admission time: when the coordinator accepted this value. Settled promotions inherit the
    /// time of the interactive value they replace.
    var inputTime: TimeInterval
    /// The control action that produced this value. Nil for work no control started, such as
    /// navigation, backing-size changes, or the quiet-period fallback.
    var action: LiveEditAction?
    /// The gesture (`beginInteraction` to `endInteraction`) that admitted this value.
    var gesture: Int?
    /// The request carried semantic masks. Such a value has a base frame and, once Vision has
    /// resolved, a resolved frame; only the resolved frame shows the masked edit.
    var hasSemanticMasks = false
    /// When the gesture ended, for a settled value that followed it.
    var releaseTime: TimeInterval?
    var renderStart: TimeInterval?
    var renderEnd: TimeInterval?
    var gpuCompletion: TimeInterval?
    /// The first time any frame for this revision reached the drawable. Later draws of the same
    /// revision never move it, so a repeated draw is not counted as a new frame.
    var drawablePresentation: TimeInterval?
    /// The first presentation whose semantic coverage was still deferred (the base frame).
    var basePresentation: TimeInterval?
    /// The first presentation with all semantic coverage applied. For an unmasked value this is
    /// the same instant as `drawablePresentation`.
    var resolvedPresentation: TimeInterval?
    /// When the coordinator handed the base and resolved frames to the surface. Presentation minus
    /// publication is the surface's own latency, separate from the render and the admission path.
    var basePublication: TimeInterval?
    var resolvedPublication: TimeInterval?
    /// Request-correlated engine stage traces for the deferred base and resolved result.
    var baseStageTimings: RenderStageTimings?
    var resolvedStageTimings: RenderStageTimings?
    /// Main-actor-only presentation timings. These are intentionally separate from renderStart/
    /// renderEnd: the latter covers completed source/adjustment processing on RenderEngine.
    var drawableAcquisitionMS: Double?
    var presentationEncodingMS: Double?
    /// The publish-path copy from the completed CI image into the retained BGRA texture. The
    /// submit value covers main-actor command encoding/commit; the GPU value is the command
    /// buffer's hardware duration and is intentionally separate from drawable quad encoding.
    var presentationMaterializationSubmitMS: Double?
    var presentationMaterializationGPUMS: Double?
    /// A zero presentedTime means the drawable was skipped (for example while occluded). Keep the
    /// measurement for diagnostics, but do not let a later retry turn this into a slow-frame
    /// sample in the presentation statistics.
    var skippedDrawable = false
    /// Draw attempts that found no drawable or command buffer while this value was the pending
    /// candidate. Nothing was submitted; each attempt is retried on the bounded pacer.
    var unavailableDrawAttempts = 0
    /// Filled from Instruments/Metal System Trace when a capture is imported into a report.
    var cpuTimeMS: Double?
    var gpuTimeMS: Double?
    var allocationBytes: Int64?
    var memoryGrowthBytes: Int64?
    var coalescedValues: Int = 0
    var staleRevisionAge: UInt64 = 0
    /// Set when a newer value superseded this one before it reached a drawable: the coordinator
    /// refused to publish it, or the surface replaced the candidate before a draw took it.
    var isStale = false
    /// Set when the render produced nothing to publish (a failed render).
    var isDiscarded = false

    var inputToPresent: TimeInterval? {
        guard let presented = drawablePresentation else { return nil }
        return max(0, (presented - inputTime) * 1_000)
    }
}

struct LiveEditReport: Sendable, Equatable {
    let samples: [LiveEditMeasurement]
    let p50InputToPresentMS: Double?
    let p95InputToPresentMS: Double?
    let p99InputToPresentMS: Double?
    let deliveredFPS: Double
    let maximumFrameGapMS: Double
    let droppedOrCoalescedValues: Int
    let maximumStaleRevisionAge: UInt64

    static func make(from samples: [LiveEditMeasurement]) -> Self {
        let presented = samples.filter { $0.drawablePresentation != nil && !$0.skippedDrawable }
        let latencies = presented.compactMap(\.inputToPresent).sorted()
        func percentile(_ p: Double) -> Double? {
            guard !latencies.isEmpty else { return nil }
            return latencies[min(latencies.count - 1, Int(Double(latencies.count - 1) * p))]
        }
        let times = presented.compactMap(\.drawablePresentation).sorted()
        let gaps = zip(times, times.dropFirst()).map { ($1 - $0) * 1_000 }
        let duration = (times.last ?? 0) - (times.first ?? 0)
        return Self(samples: samples, p50InputToPresentMS: percentile(0.50),
                    p95InputToPresentMS: percentile(0.95), p99InputToPresentMS: percentile(0.99),
                    deliveredFPS: duration > 0 ? Double(max(0, times.count - 1)) / duration : 0,
                    maximumFrameGapMS: gaps.max() ?? 0,
                    droppedOrCoalescedValues: samples.reduce(0) { $0 + $1.coalescedValues },
                    maximumStaleRevisionAge: samples.map(\.staleRevisionAge).max() ?? 0)
    }
}

/// One interaction, from `beginInteraction` to `endInteraction`.
struct LiveEditGesture: Sendable, Equatable {
    let index: Int
    let start: TimeInterval
    var end: TimeInterval?
}

/// Release-qualification summary over retained measurements. Every interval is in milliseconds.
///
/// Interactive and settled work are kept apart: value age, frame gaps, first change, and reversal
/// lag describe the gesture, and release-to-settle describes the frame that replaced it. A frame is
/// "correct" only once its semantic coverage is resolved, so a base frame that lacks a masked edit
/// never counts as a frame the user received with that edit.
struct LiveEditSummary: Sendable, Equatable {
    struct Distribution: Sendable, Equatable {
        let count: Int
        let p50MS: Double?
        let p95MS: Double?
        let p99MS: Double?
        let maximumMS: Double?

        /// Nearest-rank percentiles, so the result is exact for the given samples and needs no
        /// interpolation convention to reproduce.
        init(_ values: [Double]) {
            let sorted = values.sorted()
            count = sorted.count
            func rank(_ p: Double) -> Double? {
                guard !sorted.isEmpty else { return nil }
                let index = Int((p * Double(sorted.count)).rounded(.up)) - 1
                return sorted[min(max(index, 0), sorted.count - 1)]
            }
            p50MS = rank(0.50)
            p95MS = rank(0.95)
            p99MS = rank(0.99)
            maximumMS = sorted.last
        }
    }

    /// Gestures that admitted at least one control action.
    let gestureCount: Int
    /// Gestures with actions that produced no correct frame showing a changed value.
    let emptyGestureCount: Int
    /// Interactive values with a presented base or resolved frame.
    let interactiveBaseFrames: Int
    let interactiveCorrectFrames: Int
    /// Time from the first changed control action to the first frame showing it.
    let firstChangeMS: Distribution
    /// Time from the first masked action to its first correct (resolved) masked frame.
    let firstCorrectMaskedMS: Distribution
    /// Age of the displayed value: first presentation minus control action, one entry per value.
    let valueAgeMS: Distribution
    /// Intervals between consecutive correct interactive frames within one gesture.
    let correctFrameGapMS: Distribution
    /// Time from a direction reversal's action to the first frame showing the reversed value.
    let reversalLagMS: Distribution
    /// Time from the end of a gesture to the settled, resolved frame that replaced it.
    let releaseToSettleMS: Distribution
    /// Time from the coordinator publishing an interactive frame to its first drawable presentation.
    let publicationToPresentMS: Distribution
    /// Values a newer interactive value superseded before they rendered.
    let coalescedValues: Int
    /// Values that rendered but were refused as stale by the publication fence.
    let staleValues: Int
    /// Values superseded or cancelled before their render started.
    let unrenderedValues: Int
    /// Values that rendered but never reached the drawable (for example skipped drawables).
    let absentPresentations: Int
    /// Values whose render produced nothing to publish.
    let discardedValues: Int

    static func make(measurements: [LiveEditMeasurement], gestures: [LiveEditGesture]) -> Self {
        let interactive = measurements.filter { $0.quality == .interactive }
        var valueAges: [Double] = []
        var firstChanges: [Double] = []
        var firstMasked: [Double] = []
        var gaps: [Double] = []
        var lags: [Double] = []
        var emptyGestures = 0
        var gestureCount = 0

        for gesture in gestures {
            // Revisions are admitted in order, so sorting by revision is sorting by action time.
            let members = interactive.filter { $0.gesture == gesture.index }
                .sorted { $0.revision < $1.revision }
            let actions = members.compactMap { member in member.action.map { (member: member, action: $0) } }
            guard let first = actions.first?.action else { continue }
            let reference = first.previousValue ?? first.value
            gestureCount += 1

            /// The first frame at or after `member` that shows anything, base or resolved.
            func firstShown(atOrAfter member: LiveEditMeasurement) -> TimeInterval? {
                members.first { $0.revision >= member.revision && $0.drawablePresentation != nil }?
                    .drawablePresentation
            }

            if let change = actions.first(where: { $0.action.value != reference }),
               let shown = firstShown(atOrAfter: change.member)
            {
                firstChanges.append(Self.ms(from: change.action.time, to: shown))
            }

            if let masked = actions.first(where: { $0.member.hasSemanticMasks }),
               let correct = members.filter(\.hasSemanticMasks).compactMap(\.resolvedPresentation).min()
            {
                firstMasked.append(Self.ms(from: masked.action.time, to: correct))
            }

            let correctTimes = members.compactMap(\.resolvedPresentation).sorted()
            gaps.append(contentsOf: zip(correctTimes, correctTimes.dropFirst()).map { Self.ms(from: $0, to: $1) })

            var direction = 0
            var previous = reference
            for (member, action) in actions {
                let step = action.value > previous ? 1 : (action.value < previous ? -1 : 0)
                previous = action.value
                guard step != 0 else { continue }
                if direction != 0, step != direction, let shown = firstShown(atOrAfter: member) {
                    lags.append(Self.ms(from: action.time, to: shown))
                }
                direction = step
            }

            let hasUsefulFrame = actions.contains { entry in
                entry.action.value != reference && entry.member.resolvedPresentation != nil
            }
            if !hasUsefulFrame { emptyGestures += 1 }
        }

        for member in interactive {
            if let presented = member.drawablePresentation, let action = member.action {
                valueAges.append(Self.ms(from: action.time, to: presented))
            }
        }

        let publicationToPresent = interactive.compactMap { member -> Double? in
            guard let presented = member.drawablePresentation,
                let published = [member.basePublication, member.resolvedPublication].compactMap({ $0 }).min()
            else { return nil }
            return Self.ms(from: published, to: presented)
        }

        let releaseToSettle = measurements.compactMap { member -> Double? in
            guard member.quality != .interactive, let release = member.releaseTime,
                let settled = member.resolvedPresentation
            else { return nil }
            return Self.ms(from: release, to: settled)
        }

        return Self(
            gestureCount: gestureCount,
            emptyGestureCount: emptyGestures,
            interactiveBaseFrames: interactive.filter { $0.basePresentation != nil }.count,
            interactiveCorrectFrames: interactive.filter { $0.resolvedPresentation != nil }.count,
            firstChangeMS: Distribution(firstChanges),
            firstCorrectMaskedMS: Distribution(firstMasked),
            valueAgeMS: Distribution(valueAges),
            correctFrameGapMS: Distribution(gaps),
            reversalLagMS: Distribution(lags),
            releaseToSettleMS: Distribution(releaseToSettle),
            publicationToPresentMS: Distribution(publicationToPresent),
            coalescedValues: interactive.reduce(0) { $0 + $1.coalescedValues },
            staleValues: interactive.filter(\.isStale).count,
            unrenderedValues: interactive.filter {
                $0.renderStart == nil && $0.drawablePresentation == nil && !$0.isStale && !$0.isDiscarded
            }.count,
            absentPresentations: interactive.filter {
                $0.renderStart != nil && $0.drawablePresentation == nil && !$0.isStale && !$0.isDiscarded
            }.count,
            discardedValues: interactive.filter(\.isDiscarded).count
        )
    }

    private static func ms(from start: TimeInterval, to end: TimeInterval) -> Double {
        (end - start) * 1_000
    }
}

/// Value-only live-edit measurements for the UI and deterministic orchestration tests. Hardware
/// CPU/GPU counters remain in the accompanying Instruments trace; drawable presentation is
/// timestamped by Metal's presented callback.
///
/// Records are bounded (`maximumRetainedSamples` values and gestures) and each update is a
/// dictionary lookup plus a field write, so the instrumentation can stay on during a drag.
@MainActor
final class LiveEditTelemetry {
    static let maximumRetainedSamples = 256
    /// Records are trimmed in batches of this size. Trimming one record per insert rebuilt the
    /// whole revision index and shifted every retained record on each value, which dominated the
    /// per-value cost once the window was full. The batch bounds storage at `maximumRetainedSamples`
    /// plus this slack; `measurements` still exposes exactly the newest `maximumRetainedSamples`.
    private static let trimBatch = 64
    private var storage: [LiveEditMeasurement] = []
    private(set) var gestures: [LiveEditGesture] = []
    private var index: [UInt64: Int] = [:]
    private var openGesture: Int?
    private var nextGestureIndex = 0

    /// The newest `maximumRetainedSamples` values, oldest first.
    var measurements: [LiveEditMeasurement] {
        Array(storage.suffix(Self.maximumRetainedSamples))
    }

    /// Opens an interaction. A nested begin keeps the gesture already open.
    func beginGesture(time: TimeInterval = LiveEditTelemetryClock.now) {
        guard openGesture == nil else { return }
        let gesture = nextGestureIndex
        nextGestureIndex &+= 1
        gestures.append(LiveEditGesture(index: gesture, start: time, end: nil))
        openGesture = gesture
        if gestures.count > Self.maximumRetainedSamples {
            gestures.removeFirst(gestures.count - Self.maximumRetainedSamples)
        }
    }

    func endGesture(time: TimeInterval = LiveEditTelemetryClock.now) {
        guard let gesture = openGesture else { return }
        openGesture = nil
        if let i = gestures.lastIndex(where: { $0.index == gesture }) {
            gestures[i].end = time
        }
    }

    func input(source: ImageSource, request: RenderRequest, revision: UInt64,
               time: TimeInterval = LiveEditTelemetryClock.now, action: LiveEditAction? = nil) {
        let width = Int(request.targetSize?.width ?? source.nativeExtent.width)
        let height = Int(request.targetSize?.height ?? source.nativeExtent.height)
        storage.append(LiveEditMeasurement(
            sourceToken: KromoraTraceContext(source: source, quality: request.quality).sourceToken,
            revision: revision, quality: request.quality,
            renderWidth: width, renderHeight: height,
            requestedWidth: width, requestedHeight: height,
            effectiveWidth: width, effectiveHeight: height,
            inputTime: time, action: action, gesture: openGesture,
            hasSemanticMasks: request.document.hasSemanticMasks,
            renderStart: nil, renderEnd: nil, gpuCompletion: nil,
            drawablePresentation: nil, drawableAcquisitionMS: nil, presentationEncodingMS: nil,
            presentationMaterializationSubmitMS: nil, presentationMaterializationGPUMS: nil,
            cpuTimeMS: nil, gpuTimeMS: nil,
            allocationBytes: nil, memoryGrowthBytes: nil))
        trimIfNeeded()
        index[revision] = storage.count - 1
    }

    /// Settled work replaces the interactive value that started it. It keeps that value's
    /// admission time, action, and gesture, and records when the gesture was released.
    func promote(from sourceRevision: UInt64, to revision: UInt64, source: ImageSource,
                 request: RenderRequest, release: TimeInterval? = nil,
                 time: TimeInterval = LiveEditTelemetryClock.now) {
        let original = index[sourceRevision].map { storage[$0] }
        input(source: source, request: request, revision: revision,
              time: original?.inputTime ?? time, action: original?.action)
        guard let i = index[revision] else { return }
        storage[i].gesture = original?.gesture
        storage[i].releaseTime = release
    }

    func setEffectiveDimensions(_ revision: UInt64, width: Int, height: Int) {
        guard let i = index[revision] else { return }
        storage[i].effectiveWidth = width
        storage[i].effectiveHeight = height
    }

    func discard(_ revision: UInt64) {
        if let i = index[revision] { storage[i].isDiscarded = true }
        index.removeValue(forKey: revision)
    }

    func markStages(_ revision: UInt64, timings: RenderStageTimings, semanticCoveragePending: Bool) {
        guard let i = index[revision] else { return }
        if semanticCoveragePending {
            if storage[i].baseStageTimings == nil { storage[i].baseStageTimings = timings }
        } else if storage[i].resolvedStageTimings == nil {
            storage[i].resolvedStageTimings = timings
        }
    }

    func mark(_ revision: UInt64, renderStart: TimeInterval? = nil, renderEnd: TimeInterval? = nil,
              gpuCompletion: TimeInterval? = nil, drawablePresentation: TimeInterval? = nil) {
        guard let i = index[revision] else { return }
        if let value = renderStart { storage[i].renderStart = value }
        if let value = renderEnd { storage[i].renderEnd = value }
        if let value = gpuCompletion { storage[i].gpuCompletion = value }
        if let value = drawablePresentation {
            markPresented(revision, at: value, semanticCoveragePending: false)
        }
    }

    /// Records the coordinator handing one frame to the surface. As with presentations, the first
    /// publication of each kind wins.
    func markPublished(_ revision: UInt64, at time: TimeInterval, semanticCoveragePending: Bool) {
        guard let i = index[revision] else { return }
        if semanticCoveragePending {
            if storage[i].basePublication == nil { storage[i].basePublication = time }
        } else if storage[i].resolvedPublication == nil {
            storage[i].resolvedPublication = time
        }
    }

    /// Records one presentation of a revision. The first presentation of each kind wins, so a
    /// repeated draw of the same frame cannot move the timestamp.
    func markPresented(_ revision: UInt64, at time: TimeInterval, semanticCoveragePending: Bool) {
        guard let i = index[revision] else { return }
        if storage[i].drawablePresentation == nil { storage[i].drawablePresentation = time }
        if semanticCoveragePending {
            if storage[i].basePresentation == nil { storage[i].basePresentation = time }
        } else if storage[i].resolvedPresentation == nil {
            storage[i].resolvedPresentation = time
        }
    }

    func markPresentationTimings(_ revision: UInt64, drawableAcquisitionMS: Double,
                                 presentationEncodingMS: Double) {
        guard let i = index[revision] else { return }
        storage[i].drawableAcquisitionMS = drawableAcquisitionMS
        storage[i].presentationEncodingMS = presentationEncodingMS
    }

    func markPresentationMaterializationSubmitted(_ revision: UInt64, submitMS: Double) {
        guard let i = index[revision] else { return }
        storage[i].presentationMaterializationSubmitMS = submitMS
    }

    func markPresentationMaterializationCompleted(_ revision: UInt64, gpuMS: Double?) {
        guard let i = index[revision] else { return }
        storage[i].presentationMaterializationGPUMS = gpuMS
    }

    func markSkippedDrawable(_ revision: UInt64) {
        guard let i = index[revision] else { return }
        storage[i].skippedDrawable = true
    }

    func markUnavailableDraw(_ revision: UInt64) {
        guard let i = index[revision] else { return }
        storage[i].unavailableDrawAttempts += 1
    }

    func coalesced(_ revision: UInt64) {
        guard let i = index[revision] else { return }
        storage[i].coalescedValues += 1
    }

    func stale(_ revision: UInt64, age: UInt64) {
        guard let i = index[revision] else { return }
        storage[i].isStale = true
        storage[i].staleRevisionAge = max(storage[i].staleRevisionAge, age)
    }

    func report() -> LiveEditReport { .make(from: measurements) }
    func summary() -> LiveEditSummary {
        .make(measurements: measurements, gestures: gestures)
    }
    func reset() {
        storage.removeAll()
        gestures.removeAll()
        index.removeAll()
        openGesture = nil
    }

    private func trimIfNeeded() {
        guard storage.count > Self.maximumRetainedSamples + Self.trimBatch else { return }
        let removeCount = storage.count - Self.maximumRetainedSamples
        storage.removeFirst(removeCount)
        index = Dictionary(uniqueKeysWithValues: storage.enumerated().map { ($0.element.revision, $0.offset) })
    }
}
