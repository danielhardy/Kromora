import SwiftUI

struct SamplePhoto: Identifiable, Hashable {
    let id: String
    let title: String
    let category: Category

    enum Category: String, CaseIterable, Identifiable {
        case all = "All Photos"
        case landscape = "Landscapes"
        case people = "People"
        case street = "Street"
        var id: Self { self }
    }

    static let all: [Self] = [
        .init(id: "ai-golden-hour-landscape", title: "Golden hour", category: .landscape),
        .init(id: "ai-flat-foggy-landscape", title: "Morning fog", category: .landscape),
        .init(id: "ai-clear-backlit-portrait", title: "Backlit portrait", category: .people),
        .init(id: "ai-normal-daylight-street", title: "Daylight street", category: .street),
        .init(id: "ai-high-key-portrait", title: "High key", category: .people),
        .init(id: "ai-low-key-portrait", title: "Low key", category: .people),
    ]

    var image: UIImage {
        guard
            let url = Bundle.main.url(
                forResource: id, withExtension: "jpg", subdirectory: "PhotoIntelligence"),
            let image = UIImage(contentsOfFile: url.path)
        else {
            preconditionFailure("Missing prototype fixture: \(id)")
        }
        return image
    }
}

enum Stage: String, Hashable { case review, edit }
enum EditTool: String, CaseIterable, Identifiable {
    case light = "Light"
    case mask = "Mask"
    var id: Self { self }
    var symbol: String { self == .light ? "sun.max" : "paintbrush.pointed" }
}
enum CompareMode: String, CaseIterable, Identifiable {
    case edited = "Edited"
    case original = "Original"
    case sideBySide = "Side by side"
    var id: Self { self }
}
enum DrawingInput: String, CaseIterable, Identifiable {
    case pencil = "Pencil only"
    case finger = "Finger + Pencil"
    var id: Self { self }
}

/// The prototype stores a source-normalized focus point, independent of window dimensions.
struct Viewport: Equatable {
    var zoom: CGFloat = 1
    var focus = CGPoint(x: 0.5, y: 0.5)

    func imageRect(in pane: CGRect, imageSize: CGSize) -> CGRect {
        let fit = min(pane.width / imageSize.width, pane.height / imageSize.height)
        let size = CGSize(
            width: imageSize.width * fit * zoom, height: imageSize.height * fit * zoom)
        return CGRect(
            x: pane.midX - focus.x * size.width, y: pane.midY - focus.y * size.height,
            width: size.width, height: size.height
        )
    }

    func sourcePoint(at location: CGPoint, in pane: CGRect, imageSize: CGSize) -> CGPoint {
        let rect = imageRect(in: pane, imageSize: imageSize)
        return CGPoint(
            x: (location.x - rect.minX) / rect.width, y: (location.y - rect.minY) / rect.height)
    }

    mutating func magnify(
        by scale: CGFloat, from start: CGPoint, to end: CGPoint,
        in pane: CGRect, imageSize: CGSize
    ) {
        let anchor = sourcePoint(at: start, in: pane, imageSize: imageSize)
        zoom = min(8, max(1, zoom * scale))
        guard zoom > 1 else {
            self = Viewport()
            return
        }
        let rect = imageRect(in: pane, imageSize: imageSize)
        focus = CGPoint(
            x: anchor.x - (end.x - pane.midX) / rect.width,
            y: anchor.y - (end.y - pane.midY) / rect.height)
        clampFocus()
    }

    mutating func pan(by delta: CGPoint, in pane: CGRect, imageSize: CGSize) {
        guard zoom > 1 else { return }
        let rect = imageRect(in: pane, imageSize: imageSize)
        focus.x -= delta.x / rect.width
        focus.y -= delta.y / rect.height
        clampFocus()
    }

    private mutating func clampFocus() {
        focus.x = min(1, max(0, focus.x))
        focus.y = min(1, max(0, focus.y))
    }
}

struct Stroke: Equatable {
    var points: [CGPoint]
}

/// Mode-specific input permission is independent of UIKit recognizer delivery.
struct CanvasInputPolicy {
    var editing: Bool
    var tool: EditTool
    var compare: CompareMode
    var drawingInput: DrawingInput

    var canPaint: Bool { editing && tool == .mask && compare == .edited }
    var fingersPaint: Bool { canPaint && drawingInput == .finger }
    var panMinimumTouches: Int { fingersPaint ? 2 : 1 }
    var canReviewSwipe: Bool { !editing }

    func acceptsDrawing(_ type: UITouch.TouchType) -> Bool {
        canPaint && (type == .pencil || (type == .direct && fingersPaint))
    }
}

/// Predictions are replaced on every update and are excluded by construction from finalization.
struct StrokeBuffer {
    private(set) var realPoints: [CGPoint] = []
    private(set) var predictedPoints: [CGPoint] = []

    mutating func begin(at point: CGPoint) {
        realPoints = [point]
        predictedPoints = []
    }

    mutating func append(real: [CGPoint], predicted: [CGPoint]) {
        realPoints.append(contentsOf: real)
        predictedPoints = predicted
    }

    mutating func finish() -> Stroke {
        let stroke = Stroke(points: realPoints)
        cancel()
        return stroke
    }

    mutating func cancel() {
        realPoints = []
        predictedPoints = []
    }
}

struct SampleEdit: Equatable {
    static let exposureRange = -5.0...5.0
    static let exposureStep = 0.01
    var exposure = 0.0
    var strokes: [Stroke] = []
}

@MainActor @Observable
final class Workspace {
    var path: [Stage] = []
    var selectedID = SamplePhoto.all[0].id
    var filter: SamplePhoto.Category = .all
    var query = ""
    var gridAnchor: String?
    var tool: EditTool = .light
    var compare: CompareMode = .edited
    var drawingInput: DrawingInput =
        UIDevice.current.userInterfaceIdiom == .phone ? .finger : .pencil
    var inspectorVisible = true
    var viewport = Viewport()
    private var edits: [String: SampleEdit] = [:]
    private var undoHistory: [String: [SampleEdit]] = [:]
    private var redoHistory: [String: [SampleEdit]] = [:]
    private var exposureStart: SampleEdit?
    private(set) var reviewIDs: [String] = []

    var filtered: [SamplePhoto] {
        SamplePhoto.all.filter {
            (filter == .all || $0.category == filter)
                && (query.isEmpty || $0.title.localizedCaseInsensitiveContains(query))
        }
    }
    var photo: SamplePhoto { SamplePhoto.all.first { $0.id == selectedID } ?? SamplePhoto.all[0] }
    var edit: SampleEdit { edits[selectedID, default: SampleEdit()] }
    var canUndo: Bool { !(undoHistory[selectedID] ?? []).isEmpty }
    var canRedo: Bool { !(redoHistory[selectedID] ?? []).isEmpty }
    var viewportLabel: String {
        let zoom = "\(Int(viewport.zoom * 100)) percent zoom"
        guard viewport.zoom > 1 else { return zoom }
        let horizontal = Int((viewport.focus.x * 100).rounded())
        let vertical = Int((viewport.focus.y * 100).rounded())
        return "\(zoom), center \(horizontal) percent across, \(vertical) percent down"
    }

    func open(_ photo: SamplePhoto) {
        reviewIDs = filtered.map(\.id)
        select(photo.id)
        path = [.review]
    }

    func restore(id: String, stage: String, category: String, search: String) {
        filter = SamplePhoto.Category(rawValue: category) ?? .all
        query = search
        guard SamplePhoto.all.contains(where: { $0.id == id }) else { return }
        select(id)
        reviewIDs = filtered.map(\.id)
        if !reviewIDs.contains(id) { reviewIDs = [id] }
        if stage == Stage.review.rawValue { path = [.review] }
        if stage == Stage.edit.rawValue { path = [.review, .edit] }
    }

    func move(_ delta: Int) {
        guard let index = reviewIDs.firstIndex(of: selectedID),
            reviewIDs.indices.contains(index + delta)
        else { return }
        select(reviewIDs[index + delta])
    }

    func canMove(_ delta: Int) -> Bool {
        guard let index = reviewIDs.firstIndex(of: selectedID) else { return false }
        return reviewIDs.indices.contains(index + delta)
    }

    private func select(_ id: String) {
        finishExposure()
        if id != selectedID {
            viewport = Viewport()
            compare = .edited
        }
        selectedID = id
        gridAnchor = id
    }

    func startExposure() {
        if exposureStart == nil { exposureStart = edit }
    }

    func setExposure(_ value: Double) {
        guard value.isFinite else { return }
        let bounded = min(
            SampleEdit.exposureRange.upperBound, max(SampleEdit.exposureRange.lowerBound, value))
        let next = (bounded / SampleEdit.exposureStep).rounded() * SampleEdit.exposureStep
        guard next != edit.exposure else { return }
        var document = edit
        document.exposure = next
        if exposureStart == nil { commit(document) } else { edits[selectedID] = document }
    }

    func finishExposure() {
        guard let start = exposureStart else { return }
        exposureStart = nil
        recordUndo(start)
    }

    func addStroke(_ stroke: Stroke) {
        finishExposure()
        guard !stroke.points.isEmpty else { return }
        var document = edit
        document.strokes.append(stroke)
        commit(document)
    }

    private func commit(_ document: SampleEdit) {
        let previous = edit
        edits[selectedID] = document
        recordUndo(previous)
    }

    private func recordUndo(_ previous: SampleEdit) {
        guard previous != edit else { return }
        undoHistory[selectedID, default: []].append(previous)
        redoHistory[selectedID] = []
    }

    func undo() {
        finishExposure()
        guard let previous = undoHistory[selectedID]?.popLast() else { return }
        redoHistory[selectedID, default: []].append(edit)
        edits[selectedID] = previous
    }

    func redo() {
        finishExposure()
        guard let next = redoHistory[selectedID]?.popLast() else { return }
        undoHistory[selectedID, default: []].append(edit)
        edits[selectedID] = next
    }
}
