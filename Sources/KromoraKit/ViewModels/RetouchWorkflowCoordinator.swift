import CoreGraphics
import Foundation
import SwiftUI

@MainActor
protocol RetouchWorkflowDestination: AnyObject {
    var document: EditDocument { get }
    var sourceSize: CGSize { get }
    func updateDocument(_ transform: (inout EditDocument) -> Void)
    /// Searches for and persists an automatic source. `isCurrent` is the coordinator's fence for this
    /// invocation; the destination must consult it after its last suspension and before it mutates.
    func pickRetouchSource(spotID: UUID, rank: Int, isCurrent: @MainActor () -> Bool) async
    func setRetouchCanvasActive(_ active: Bool)
    func beginUndoGrouping()
    func endUndoGrouping()
    /// The open photo, or `nil` when none is installed. Analysis results are only valid for it.
    var retouchAnalysisSource: ImageSource? { get }
    func retouchAnalysisProxy(source: ImageSource) async -> RetouchAnalysisProxy?
    func publishRetouchStatus(_ message: String)
    /// The photo whose document edits now go to. It can change before its source is installed.
    var retouchDocumentID: PhotoAssetID? { get }
}

extension RetouchWorkflowDestination {
    var retouchDocumentID: PhotoAssetID? { nil }
}

/// Owns transient retouch selection and gestures; each completed pointer action is one document edit.
@MainActor
final class RetouchWorkflowCoordinator {
    enum Gesture: Equatable {
        case create, move(UUID), source(UUID), suggestion(UUID), eye(UUID), newEye
    }
    let interactionState = RetouchInteractionState()
    weak var destination: (any RetouchWorkflowDestination)?
    private var gesture: Gesture?
    /// The photo the gesture started on. Nothing from it may reach another.
    private var gestureDocumentID: PhotoAssetID?
    private var startEyeCenter: CGPoint?
    private var newEyeWasMoved = false
    private var startPoint: CGPoint = .zero
    private var startRegion: RetouchRegion?
    private var startSource: RetouchSource?
    private var samples: [BrushSample] = []
    private var manualSourceOffset: CGVector?
    private var pendingRegion: RetouchRegion?
    private var pendingSource: RetouchSource?
    private var isShiftSegment = false
    private var isCommandCreatingSource = false
    private var startSuggestion: RetouchDustSuggestion?
    private var suggestionWasMoved = false
    private var isResizingSuggestion = false

    // Analysis lifecycle. A generation is bumped to invalidate a request *before* anything is
    // awaited, because cancellation alone cannot stop a cancellation-oblivious proxy provider from
    // returning and publishing. Each lane runs at most one request and holds one replaceable pending one.
    private struct AnalysisRequest {
        let generation: Int
        let epoch: Int
        let source: ImageSource
        let fingerprint: String
        let threshold: Double
    }
    @MainActor private final class Lane {
        let maximum: Int
        var generation = 0
        /// Bumped by invalidation; a loop belonging to an older epoch drains nothing further.
        var epoch = 0
        var runningEpoch: Int?
        var task: Task<Void, Never>?
        var pending: AnalysisRequest?
        init(maximum: Int) { self.maximum = maximum }
    }
    private var isShutDown = false

    // Source-pick lifecycle. A pick is bound to the photo that was open when it started, to the
    // `pickSession` (bumped whenever the photo changes or the coordinator shuts down), and to a
    // per-spot generation so only the newest request for a spot may publish. Every task is owned here
    // and awaited by `shutdown`.
    private struct PickOperation {
        let id: Int
        let spotID: UUID
        /// The open photo when the pick started; `nil` when none was open.
        let fingerprint: String?
        let session: Int
        let closesUndoGroup: Bool
    }
    private var pickSession = 0
    private var nextPickID = 0
    private var latestPickBySpot: [UUID: Int] = [:]
    private var pickTasks: [Int: Task<Void, Never>] = [:]
    private let detectLane = Lane(maximum: 500)
    private let visualizationLane = Lane(maximum: 1_000)
    private let worker: RetouchDustAnalysisWorker
    /// Fingerprint of the photo that owns `interactionState.dustSuggestions`.
    private var suggestionOwner: String?

    init(destination: (any RetouchWorkflowDestination)? = nil,
         worker: RetouchDustAnalysisWorker = RetouchDustAnalysisWorker()) {
        self.destination = destination
        self.worker = worker
    }

    func setArmed(_ armed: Bool) {
        if armed {
            interactionState.arm()
        } else {
            cancelGesture()
            interactionState.disarm()
        }
        destination?.setRetouchCanvasActive(armed)
    }

    /// `hitSlop` is extra reach around handles for touch, as a fraction of the shorter source
    /// side. Zero keeps pointer hit testing.
    func beginGesture(
        at point: CGPoint, pressure: Double? = nil, modifiers: EventModifiers = [],
        hitSlop: Double = 0
    ) {
        guard !isShutDown, let destination, interactionState.isArmed, normalized(point) else { return }
        startPoint = point
        gestureDocumentID = destination.retouchDocumentID
        if interactionState.editsEyes {
            beginEyeGesture(at: point, reach: hitSlop)
            return
        }
        isShiftSegment = modifiers.contains(.shift)
        isCommandCreatingSource = modifiers.contains(.command)
        if let suggestion = hitSuggestion(point) {
            interactionState.select(nil)
            gesture = .suggestion(suggestion.id)
            startSuggestion = suggestion
            let size = destination.sourceSize
            let distance = hypot((point.x - suggestion.point.x) * size.width,
                                 (point.y - suggestion.point.y) * size.height)
            isResizingSuggestion = distance >= suggestion.radius * min(size.width, size.height) * 0.65
            return
        }
        if modifiers.contains(.option), let hit = hitTest(point, spots: destination.document.retouch.spots) {
            deleteSpot(hit.id); return
        }
        if hitSlop > 0 {
            let spots = destination.document.retouch.spots
            if let handle = nearestHandle(to: point, spots: spots, reach: hitSlop) {
                beginDrag(of: handle.spot, source: handle.isSource)
            } else {
                beginStroke(at: point, pressure: pressure)
            }
            return
        }
        if let sourceHit = destination.document.retouch.spots.reversed().first(where: {
            $0.source != nil && distance(point, sourcePoint(of: $0)) < max($0.region.radius * 1.5, 0.006)
        }) {
            beginDrag(of: sourceHit, source: true)
            return
        }
        if let hit = hitTest(point, spots: destination.document.retouch.spots) {
            let isSource =
                hit.source != nil
                && distance(point, sourcePoint(of: hit)) < max(hit.region.radius * 1.5, 0.006)
            beginDrag(of: hit, source: isSource)
            return
        }
        beginStroke(at: point, pressure: pressure)
    }

    /// The closest handle within reach. Only the selected spot draws its source ring, so only that
    /// source can be picked up.
    private func nearestHandle(
        to point: CGPoint, spots: [RetouchSpot], reach: Double
    ) -> (spot: RetouchSpot, isSource: Bool)? {
        var best: (spot: RetouchSpot, isSource: Bool, distance: Double)?
        func consider(_ spot: RetouchSpot, isSource: Bool, at center: CGPoint) {
            let separation = distance(point, center)
            // The whole circle takes a touch, however large the brush was.
            guard separation <= max(reach, spot.region.radius, 0.006),
                separation <= (best?.distance ?? .infinity)
            else { return }
            best = (spot, isSource, separation)
        }
        // Hidden spots keep a faint circle, which is how they are chosen and shown again.
        for spot in spots {
            guard let center = spot.region.samples.first?.point else { continue }
            if spot.id == interactionState.selectedSpotID, spot.source != nil {
                consider(spot, isSource: true, at: sourcePoint(of: spot))
            }
            consider(spot, isSource: false, at: center)
        }
        return best.map { ($0.spot, $0.isSource) }
    }

    private func beginDrag(of spot: RetouchSpot, source isSource: Bool) {
        interactionState.select(spot.id)
        startSource = spot.source
        if isSource {
            gesture = .source(spot.id)
            interactionState.setHandle(.source(spot.id))
        } else {
            gesture = .move(spot.id)
            startRegion = spot.region
            interactionState.setHandle(.destination(spot.id))
        }
    }

    private func beginStroke(at point: CGPoint, pressure: Double?) {
        interactionState.select(nil)
        gesture = .create
        interactionState.setHandle(.create)
        let anchor = isShiftSegment ? interactionState.shiftClickAnchor : nil
        samples = anchor.map { [BrushSample(point: $0), BrushSample(point: point, pressure: pressure)] }
            ?? [BrushSample(point: point, pressure: pressure)]
        interactionState.setDraft(samples, radius: interactionState.radius, feather: interactionState.feather)
    }

    func updateGesture(to point: CGPoint, pressure: Double? = nil) {
        guard let destination, let gesture, normalized(point) else { return }
        switch gesture {
        case .eye:
            guard let start = startEyeCenter else { return }
            interactionState.setDraftEyeCenter(
                clampedEyeCenter(
                    CGPoint(x: start.x + point.x - startPoint.x, y: start.y + point.y - startPoint.y)))
        case .newEye:
            newEyeWasMoved = true
        case .create:
            if isCommandCreatingSource {
                pendingSource = .manual(offset: CGVector(dx: point.x - startPoint.x, dy: point.y - startPoint.y))
                return
            }
            if isShiftSegment {
                let anchor = interactionState.shiftClickAnchor ?? startPoint
                samples = [BrushSample(point: anchor), BrushSample(point: point, pressure: pressure)]
            } else {
                if let previous = samples.last,
                   BrushMaskMath.physicalDistance(previous.point, point, sourceSize: destination.sourceSize) >= 0.5,
                   samples.count < 4_096 {
                    samples.append(BrushSample(point: point, pressure: pressure))
                }
            }
            interactionState.setDraft(samples, radius: interactionState.radius, feather: interactionState.feather)
        case .move:
            guard let initial = startRegion else { return }
            var moved = initial
            let dx = point.x - startPoint.x, dy = point.y - startPoint.y
            moved.samples = initial.samples.map { BrushSample(point: CGPoint(x: $0.point.x + dx, y: $0.point.y + dy), pressure: $0.pressure) }
            pendingRegion = moved
            if case .manual(let offset)? = startSource {
                pendingSource = .manual(offset: CGVector(dx: offset.dx - dx, dy: offset.dy - dy))
            }
            interactionState.setDraft(moved.samples, radius: moved.radius, feather: interactionState.feather)
        case .source(let id):
            guard let spot = destination.document.retouch.spots.first(where: { $0.id == id }) else { return }
            let dest = spot.region.samples.first?.point ?? startPoint
            manualSourceOffset = CGVector(dx: point.x - dest.x, dy: point.y - dest.y)
            pendingSource = .manual(offset: manualSourceOffset ?? .zero)
            interactionState.setDraftSourceOffset(manualSourceOffset)
        case .suggestion(let id):
            guard let original = startSuggestion else { return }
            let size = destination.sourceSize
            suggestionWasMoved = hypot((point.x - original.point.x) * size.width,
                                       (point.y - original.point.y) * size.height) > 2
            let radius = isResizingSuggestion
                ? min(0.25, max(0.0005, hypot((point.x - original.point.x) * destination.sourceSize.width,
                                             (point.y - original.point.y) * destination.sourceSize.height)
                                / min(destination.sourceSize.width, destination.sourceSize.height)))
                : original.radius
            let moved = RetouchDustSuggestion(id: original.id, point: isResizingSuggestion ? original.point : point, radius: radius,
                                               confidence: original.confidence, seed: original.seed)
            interactionState.setDustSuggestions(interactionState.dustSuggestions.map { $0.id == id ? moved : $0 })
        }
    }

    func endGesture() {
        guard !isShutDown, let destination, let gesture else { return }
        guard gestureDocumentID == destination.retouchDocumentID else {
            cancelGesture()
            return
        }
        switch gesture {
        case .eye(let id):
            if let center = interactionState.draftEyeCenter { updateEye(id) { $0.center = center } }
        case .newEye:
            if !newEyeWasMoved { addEye(at: startPoint) }
        case .create:
            guard !samples.isEmpty else { cancelGesture(); return }
            let id = UUID()
            let sourceSamples = BrushMaskMath.resampledAndSimplified(
                samples, sourceSize: destination.sourceSize, radius: interactionState.radius)
            let region = RetouchRegion(samples: sourceSamples, radius: interactionState.radius)
            var spot = RetouchSpot(id: id, mode: interactionState.mode, region: region,
                                   feather: interactionState.feather, opacity: interactionState.opacity)
            if let pendingSource { spot.source = pendingSource }
            if samples.count == 1, pendingSource == nil { spot.source = nil }
            let needsAutoPick = pendingSource == nil
            if needsAutoPick { destination.beginUndoGrouping() }
            destination.updateDocument { $0.retouch.spots.append(spot) }
            interactionState.select(id)
            interactionState.setShiftClickAnchor(samples.last?.point)
            if needsAutoPick { startPick(spotID: id, rank: 0, closesUndoGroup: true) }
        case .move(let id):
            let needsAutoPick: Bool = {
                guard pendingRegion != nil, pendingSource == nil,
                      let spot = destination.document.retouch.spots.first(where: { $0.id == id }),
                      case .auto? = spot.source
                else { return false }
                return true
            }()
            if needsAutoPick { destination.beginUndoGrouping() }
            if let pendingRegion { updateSpot(id) { $0.region = pendingRegion; if let pendingSource { $0.source = pendingSource } } }
            if needsAutoPick { startPick(spotID: id, rank: 0, closesUndoGroup: true) }
        case .source(let id):
            if let pendingSource { updateSpot(id) { $0.source = pendingSource } }
        case .suggestion(let id):
            if !suggestionWasMoved { acceptDustSuggestion(id) }
            startSuggestion = nil
        }
        self.gesture = nil; startRegion = nil; startSource = nil; startEyeCenter = nil; newEyeWasMoved = false; samples = []; manualSourceOffset = nil; pendingRegion = nil; pendingSource = nil; isCommandCreatingSource = false; startSuggestion = nil; suggestionWasMoved = false; isResizingSuggestion = false
        interactionState.clearGesture()
    }

    func cancelGesture() {
        if case .suggestion(let id) = gesture, let startSuggestion {
            interactionState.setDustSuggestions(
                interactionState.dustSuggestions.map { $0.id == id ? startSuggestion : $0 })
        }
        gesture = nil; startRegion = nil; startSource = nil; startEyeCenter = nil; newEyeWasMoved = false; samples = []; manualSourceOffset = nil; pendingRegion = nil; pendingSource = nil; isCommandCreatingSource = false; startSuggestion = nil; suggestionWasMoved = false; isResizingSuggestion = false
        interactionState.clearGesture()
    }

    // MARK: Tools and eyes

    enum Tool: String, CaseIterable, Sendable {
        case heal = "Heal", clone = "Clone", redEye = "Red Eye"
    }

    var tool: Tool {
        interactionState.editsEyes ? .redEye : interactionState.mode == .clone ? .clone : .heal
    }

    func selectTool(_ tool: Tool) {
        guard tool != self.tool else { return }
        cancelGesture()
        interactionState.editsEyes = tool == .redEye
        if tool == .redEye {
            interactionState.select(nil)
            interactionState.hover(nil, at: nil)
        } else {
            interactionState.selectEye(nil)
            interactionState.mode = tool == .clone ? .clone : .heal
        }
    }

    var selectedSpot: RetouchSpot? {
        destination?.document.retouch.spots.first { $0.id == interactionState.selectedSpotID }
    }

    var selectedEye: EyeCorrection? {
        destination?.document.retouch.eyes.first { $0.id == interactionState.selectedEyeID }
    }

    func selectEye(_ id: UUID?) {
        interactionState.selectEye(id)
        if let eye = selectedEye { interactionState.eyeKind = eye.kind }
    }

    func addEye(at center: CGPoint = CGPoint(x: 0.5, y: 0.5)) {
        guard !isShutDown, let destination else { return }
        let eye = EyeCorrection(kind: interactionState.eyeKind, center: center)
        destination.updateDocument { $0.retouch.eyes.append(eye) }
        interactionState.selectEye(eye.id)
    }

    func updateEye(_ id: UUID, _ change: (inout EyeCorrection) -> Void) {
        guard !isShutDown else { return }
        destination?.updateDocument { document in
            guard let index = document.retouch.eyes.firstIndex(where: { $0.id == id }) else { return }
            change(&document.retouch.eyes[index])
        }
    }

    func setEyeKind(_ kind: EyeKind) {
        interactionState.eyeKind = kind
        if let eye = selectedEye { updateEye(eye.id) { $0.kind = kind } }
    }

    func deleteEye(_ id: UUID) {
        guard !isShutDown else { return }
        destination?.updateDocument { $0.retouch.eyes.removeAll { $0.id == id } }
        if interactionState.selectedEyeID == id { interactionState.selectEye(nil) }
    }

    func nudgeSelectedEye(dx: Int, dy: Int) {
        guard let eye = selectedEye else { return }
        let delta = nudgeVector(dx: dx, dy: dy)
        updateEye(eye.id) {
            $0.center = clampedEyeCenter(
                CGPoint(x: $0.center.x + delta.dx, y: $0.center.y + delta.dy))
        }
    }

    func toggleSelectedVisibility() {
        if interactionState.editsEyes {
            if let eye = selectedEye { updateEye(eye.id) { $0.isVisible.toggle() } }
        } else if let spot = selectedSpot {
            updateSpot(spot.id) { $0.isVisible.toggle() }
        }
    }

    func deleteSelectedItem() {
        if interactionState.editsEyes {
            if let eye = selectedEye { deleteEye(eye.id) }
        } else {
            deleteSelected()
        }
    }

    func resetAll() {
        guard !isShutDown else { return }
        cancelGesture()
        destination?.updateDocument { $0.retouch = .neutral }
        interactionState.select(nil)
        interactionState.selectEye(nil)
        interactionState.setShiftClickAnchor(nil)
    }

    private func beginEyeGesture(at point: CGPoint, reach: Double) {
        let size = destination?.sourceSize ?? CGSize(width: 1, height: 1)
        let short = max(min(size.width, size.height), 1)
        let hit = (destination?.document.retouch.eyes ?? [])
            .map { eye in
                (eye: eye, separation: distance(point, eye.center),
                 extent: max(eye.radiusX * size.width, eye.radiusY * size.height) / short)
            }
            .filter { $0.separation <= max(reach, $0.extent, 0.006) }
            .min { $0.separation < $1.separation }
        if let eye = hit?.eye {
            selectEye(eye.id)
            gesture = .eye(eye.id)
            startEyeCenter = eye.center
            interactionState.setHandle(.eye(eye.id))
        } else {
            interactionState.selectEye(nil)
            gesture = .newEye
        }
    }

    private func clampedEyeCenter(_ point: CGPoint) -> CGPoint {
        CGPoint(x: min(max(point.x, 0), 1), y: min(max(point.y, 0), 1))
    }

    func deleteSelected() { if let id = interactionState.selectedSpotID { deleteSpot(id) } }

    /// Keyboard and VoiceOver movement of the selected spot. Each press is the edit a drag would
    /// commit: a manual source keeps its absolute place, and an automatic source is searched again.
    func nudgeSelectedSpot(dx: Int, dy: Int) {
        guard let spot = selectedSpotForNudge(), let destination else { return }
        let delta = nudgeVector(dx: dx, dy: dy)
        let isAutomatic: Bool = {
            if case .auto? = spot.source { return true }
            return false
        }()
        supersedePick(for: spot.id)
        if isAutomatic { destination.beginUndoGrouping() }
        let source = spot.source
        updateSpot(spot.id) { target in
            target.region.samples = target.region.samples.map {
                let point = CGPoint(x: $0.point.x + delta.dx, y: $0.point.y + delta.dy)
                return BrushSample(point: point, pressure: $0.pressure)
            }
            if case .manual(let offset)? = source {
                let moved = CGVector(dx: offset.dx - delta.dx, dy: offset.dy - delta.dy)
                target.source = .manual(offset: moved)
            }
        }
        if isAutomatic { startPick(spotID: spot.id, rank: 0, closesUndoGroup: true) }
    }

    /// Keyboard and VoiceOver movement of the selected spot's source, as dragging its ring would
    /// commit. Moving an automatic source makes it manual at the nudged place.
    func nudgeSelectedSource(dx: Int, dy: Int) {
        guard let spot = selectedSpotForNudge() else { return }
        let delta = nudgeVector(dx: dx, dy: dy)
        let offset = spot.source?.offset ?? .zero
        let source = CGVector(dx: offset.dx + delta.dx, dy: offset.dy + delta.dy)
        supersedePick(for: spot.id)
        updateSpot(spot.id) { $0.source = .manual(offset: source) }
    }

    private func selectedSpotForNudge() -> RetouchSpot? {
        guard !isShutDown, let id = interactionState.selectedSpotID else { return nil }
        return destination?.document.retouch.spots.first(where: { $0.id == id })
    }

    /// One nudge step is a fixed share of the shorter source side, so one press moves the same
    /// distance on screen on either axis.
    static let nudgeStep = 0.005

    private func nudgeVector(dx: Int, dy: Int) -> CGVector {
        let size = destination?.sourceSize ?? CGSize(width: 1, height: 1)
        let width = max(size.width, 1)
        let height = max(size.height, 1)
        let step = Self.nudgeStep * min(width, height)
        return CGVector(dx: Double(dx) * step / width, dy: Double(dy) * step / height)
    }

    func deleteSpot(_ id: UUID) {
        guard !isShutDown else { return }
        destination?.updateDocument { $0.retouch.spots.removeAll { $0.id == id } }
        if interactionState.selectedSpotID == id { interactionState.select(nil) }
        if interactionState.shiftClickAnchor != nil { interactionState.setShiftClickAnchor(nil) }
    }
    func acceptDustSuggestion(_ id: UUID) {
        guard !isShutDown, suggestionsBelongToCurrentSource() else { return }
        guard let suggestion = interactionState.dustSuggestions.first(where: { $0.id == id }) else { return }
        addDustSpot(suggestion)
        interactionState.removeDustSuggestion(id)
    }
    func acceptAllDustSuggestions() {
        guard !isShutDown, suggestionsBelongToCurrentSource() else { return }
        let suggestions = interactionState.dustSuggestions
        guard !suggestions.isEmpty else { return }
        destination?.beginUndoGrouping()
        for suggestion in suggestions { addDustSpot(suggestion) }
        destination?.endUndoGrouping()
        interactionState.setDustSuggestions([])
    }
    func dismissDustSuggestion(_ id: UUID) { interactionState.removeDustSuggestion(id) }
    func dismissAllDustSuggestions() { interactionState.setDustSuggestions([]) }
    /// A stale command must never insert one photo's coordinates into another photo's document.
    private func suggestionsBelongToCurrentSource() -> Bool {
        if interactionState.dustSuggestions.isEmpty { return false }
        if let owner = suggestionOwner, owner == destination?.retouchAnalysisSource?.cacheFingerprint { return true }
        interactionState.setDustSuggestions([])
        suggestionOwner = nil
        return false
    }

    // MARK: Analysis lifecycle

    func detectDust() {
        guard !isShutDown else { return }
        guard let destination, let source = destination.retouchAnalysisSource else {
            invalidate(detectLane)
            destination?.publishRetouchStatus("Dust detection could not analyze this photo")
            return
        }
        submit(source: source, to: detectLane)
    }

    /// Publishes suggestions together with the photo that owns them.
    func install(_ suggestions: [RetouchDustSuggestion], owner: String) {
        suggestionOwner = owner
        interactionState.setDustSuggestions(suggestions)
    }

    func toggleVisualization() {
        interactionState.visualizationEnabled.toggle()
        refreshVisualization()
    }

    func setVisualizationThreshold(_ threshold: Double) {
        interactionState.visualizationThreshold = min(0.12, max(0.005, threshold))
        guard interactionState.visualizationEnabled else { return }
        refreshVisualization()
    }

    private func refreshVisualization() {
        guard !isShutDown, interactionState.visualizationEnabled,
              let source = destination?.retouchAnalysisSource else {
            invalidate(visualizationLane)
            interactionState.setVisualizationCandidates([])
            return
        }
        submit(source: source, to: visualizationLane)
    }

    /// Latest request wins: it replaces any pending one, and starts a drain loop only when none is alive
    /// for the current epoch. A loop that outlives an invalidation is awaited, never run concurrently.
    private func submit(source: ImageSource, to lane: Lane) {
        lane.generation &+= 1
        lane.pending = AnalysisRequest(generation: lane.generation, epoch: lane.epoch, source: source,
                                       fingerprint: source.cacheFingerprint,
                                       threshold: interactionState.visualizationThreshold)
        guard lane.runningEpoch != lane.epoch else { return }
        let epoch = lane.epoch
        let previous = lane.task
        lane.runningEpoch = epoch
        lane.task = Task { [weak self] in
            await previous?.value
            while let self, lane.epoch == epoch, let request = lane.pending {
                lane.pending = nil
                await self.run(request, in: lane)
            }
            if lane.runningEpoch == epoch { lane.runningEpoch = nil }
        }
    }

    private func invalidate(_ lane: Lane) {
        lane.generation &+= 1
        lane.epoch &+= 1
        lane.pending = nil
        lane.task?.cancel()
    }

    private func run(_ request: AnalysisRequest, in lane: Lane) async {
        guard let destination, isLive(request, in: lane) else { return }
        let isDetect = lane === detectLane
        if !(await worker.hasAnalysis(for: request.fingerprint)) {
            let proxy = await destination.retouchAnalysisProxy(source: request.source)
            // A superseded request on the same photo still builds the shared analysis for its successor.
            guard isLive(request, in: lane) else { return }
            guard let proxy else {
                if isCurrent(request, in: lane) {
                    if isDetect { destination.publishRetouchStatus("Dust detection could not analyze this photo") }
                    else { interactionState.setVisualizationCandidates([]) }
                }
                return
            }
            guard await worker.prepare(key: request.fingerprint, proxy: proxy) else { return }
        }
        guard isCurrent(request, in: lane) else { return }
        let found = await worker.select(key: request.fingerprint, threshold: request.threshold, maximum: lane.maximum)
        guard isCurrent(request, in: lane), let found else { return }
        if isDetect {
            install(found, owner: request.fingerprint)
            destination.publishRetouchStatus("Found \(found.count) dust suggestions")
        } else {
            interactionState.setVisualizationCandidates(found)
        }
    }

    /// The request still targets the open photo in a live epoch, even if a newer request supersedes it.
    private func isLive(_ request: AnalysisRequest, in lane: Lane) -> Bool {
        !isShutDown && request.epoch == lane.epoch
            && destination?.retouchAnalysisSource?.cacheFingerprint == request.fingerprint
    }

    private func isCurrent(_ request: AnalysisRequest, in lane: Lane) -> Bool {
        isLive(request, in: lane) && request.generation == lane.generation
            && (lane !== visualizationLane || interactionState.visualizationEnabled)
    }

    /// The open photo changed or was removed: drop everything that belonged to the previous one.
    /// User preferences (threshold, overlay policy, visualization toggle) are preserved.
    func activeSourceDidChange() {
        invalidateAnalysis()
        invalidatePicks()
        cancelGesture()
        interactionState.resetPhotoState()
        if destination?.retouchAnalysisSource == nil { Task { [worker] in await worker.reset() } }
        if !isShutDown { refreshVisualization() }
    }

    func shutdown() async {
        isShutDown = true
        invalidateAnalysis()
        invalidatePicks()
        cancelGesture()
        interactionState.resetPhotoState()
        interactionState.setVisualizationCandidates([])
        // Each loop chains after its predecessor, so the latest task covers all owned work.
        await detectLane.task?.value
        await visualizationLane.task?.value
        for task in Array(pickTasks.values) { await task.value }
        await worker.reset()
    }

    private func invalidateAnalysis() {
        invalidate(detectLane)
        invalidate(visualizationLane)
        suggestionOwner = nil
    }

    private func addDustSpot(_ suggestion: RetouchDustSuggestion) {
        let sample = BrushSample(point: suggestion.point)
        let spot = RetouchSpot(id: suggestion.id, mode: .heal,
            region: RetouchRegion(samples: [sample], radius: suggestion.radius), seed: suggestion.seed)
        guard !isShutDown else { return }
        destination?.updateDocument { $0.retouch.spots.append(spot) }
        interactionState.select(spot.id)
    }
    private func hitSuggestion(_ point: CGPoint) -> RetouchDustSuggestion? {
        let size = destination?.sourceSize ?? CGSize(width: 1, height: 1)
        return interactionState.dustSuggestions.reversed().first { suggestion in
            hypot((point.x - suggestion.point.x) * size.width, (point.y - suggestion.point.y) * size.height)
                <= max(suggestion.radius * min(size.width, size.height) * 1.5, 0.008 * min(size.width, size.height))
        }
    }
    func nextSource() {
        guard !isShutDown, let d = destination, let id = interactionState.selectedSpotID,
              let spot = d.document.retouch.spots.first(where: { $0.id == id }) else { return }
        let rank: Int = { if case .auto(_, let r)? = spot.source { return r + 1 }; return 0 }()
        startPick(spotID: id, rank: rank, closesUndoGroup: false)
    }

    /// Launches an owned pick. The newest request for a spot supersedes older ones, and nothing from a
    /// request outlives a photo change or shutdown.
    private func startPick(spotID: UUID, rank: Int, closesUndoGroup: Bool) {
        guard !isShutDown, let destination else { return }
        // Superseded work cannot publish, so stop spending render/search time on it as well. The
        // invocation fence remains necessary because providers may not observe cancellation.
        if let previousID = latestPickBySpot[spotID] {
            pickTasks[previousID]?.cancel()
        }
        let fingerprint = destination.retouchAnalysisSource?.cacheFingerprint
        nextPickID &+= 1
        let operation = PickOperation(id: nextPickID, spotID: spotID, fingerprint: fingerprint,
                                      session: pickSession, closesUndoGroup: closesUndoGroup)
        latestPickBySpot[spotID] = operation.id
        interactionState.setSolving(spotID, true)
        pickTasks[operation.id] = Task { [weak self, weak destination] in
            await destination?.pickRetouchSource(spotID: spotID, rank: rank) { [weak self] in
                self?.isCurrent(operation) ?? false
            }
            self?.finish(operation)
        }
    }

    /// The pick still targets the open photo in a live session and is the newest request for its spot.
    private func isCurrent(_ operation: PickOperation) -> Bool {
        isPhotoCurrent(operation) && latestPickBySpot[operation.spotID] == operation.id
    }

    private func isPhotoCurrent(_ operation: PickOperation) -> Bool {
        !isShutDown && operation.session == pickSession
            && destination?.retouchAnalysisSource?.cacheFingerprint == operation.fingerprint
    }

    private func finish(_ operation: PickOperation) {
        pickTasks[operation.id] = nil
        if latestPickBySpot[operation.spotID] == operation.id {
            latestPickBySpot[operation.spotID] = nil
            interactionState.setSolving(operation.spotID, false)
        }
        // Only the photo that opened the undo group may close it; a stale completion must not
        // end the group that now belongs to another photo.
        if operation.closesUndoGroup, isPhotoCurrent(operation) { destination?.endUndoGrouping() }
    }

    /// Ends the newest pick for a spot without letting it publish, so a hand edit cannot be
    /// overwritten by a search that started before it.
    private func supersedePick(for spotID: UUID) {
        guard let operationID = latestPickBySpot.removeValue(forKey: spotID) else { return }
        pickTasks[operationID]?.cancel()
        interactionState.setSolving(spotID, false)
    }

    /// Invalidates every pick before anything is awaited: cancellation cannot stop a pick that ignores it.
    private func invalidatePicks() {
        pickSession &+= 1
        latestPickBySpot = [:]
        for task in pickTasks.values { task.cancel() }
    }

    func hover(at point: CGPoint) {
        interactionState.hover(hitTest(point, spots: destination?.document.retouch.spots ?? [])?.id, at: point)
    }
    func hitTest(_ point: CGPoint, spots: [RetouchSpot]) -> RetouchSpot? {
        spots.reversed().first { spot in
            guard let center = spot.region.samples.first?.point else { return false }
            return distance(point, center) <= max(spot.region.radius * 0.25, 0.006)
        }
    }
    func updateSpot(_ id: UUID, _ change: (inout RetouchSpot) -> Void) {
        guard !isShutDown else { return }
        destination?.updateDocument { doc in
            guard let index = doc.retouch.spots.firstIndex(where: { $0.id == id }) else { return }
            change(&doc.retouch.spots[index])
        }
    }
    private func sourcePoint(of spot: RetouchSpot) -> CGPoint {
        let p = spot.region.samples.first?.point ?? .zero
        let o = spot.source?.offset ?? .zero
        return CGPoint(x: p.x + o.dx, y: p.y + o.dy)
    }
    private func normalized(_ p: CGPoint) -> Bool { p.x >= 0 && p.x <= 1 && p.y >= 0 && p.y <= 1 }
    private func distance(_ a: CGPoint, _ b: CGPoint) -> Double {
        let size = destination?.sourceSize ?? CGSize(width: 1, height: 1)
        return hypot((a.x-b.x)*size.width, (a.y-b.y)*size.height) / max(min(size.width,size.height),1)
    }
}
