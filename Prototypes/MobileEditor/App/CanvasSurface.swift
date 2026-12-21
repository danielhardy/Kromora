import SwiftUI
import UIKit

struct CanvasSurface: UIViewRepresentable {
    var workspace: Workspace
    var editing: Bool
    @Environment(\.scenePhase) private var scenePhase

    func makeUIView(context: Context) -> PhotoCanvas { PhotoCanvas() }

    func updateUIView(_ view: PhotoCanvas, context: Context) {
        view.update(workspace: workspace, editing: editing, active: scenePhase == .active)
    }

    static func dismantleUIView(_ view: PhotoCanvas, coordinator: ()) {
        view.cancelStroke()
    }
}

/// Isolated UIKit arbitration spike. The only committed samples are real touch locations.
/// The shared renderer will replace drawing of the fixture while retaining the input boundary.
final class PhotoCanvas: UIView, UIGestureRecognizerDelegate {
    private weak var workspace: Workspace?
    private var editing = false
    private var photoID = ""
    private var image: UIImage?
    private var previousBounds = CGRect.zero
    private var drawingTouch: UITouch?
    private var strokeBuffer = StrokeBuffer()
    private var panUsedForPinch = false
    private var previousDrawingInput: DrawingInput?
    private var priorPinchCenter = CGPoint.zero
    private var pinchPane = CGRect.zero
    private var panPane = CGRect.zero
    private lazy var pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched))
    private lazy var pan = UIPanGestureRecognizer(target: self, action: #selector(panned))
    private lazy var scroll = UIPanGestureRecognizer(target: self, action: #selector(panned))
    private lazy var doubleTap = UITapGestureRecognizer(
        target: self, action: #selector(doubleTapped))

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = UIColor(white: 0.08, alpha: 1)
        isOpaque = true
        isMultipleTouchEnabled = true
        isAccessibilityElement = true
        accessibilityTraits = [.image, .adjustable]
        accessibilityIdentifier = "photoCanvas"

        let direct = NSNumber(value: UITouch.TouchType.direct.rawValue)
        let pointer = NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)
        pinch.allowedTouchTypes = [direct]
        pan.allowedTouchTypes = [direct, pointer]
        scroll.allowedTouchTypes = []
        scroll.allowedScrollTypesMask = .all
        doubleTap.allowedTouchTypes = [direct, pointer]
        doubleTap.numberOfTapsRequired = 2
        for recognizer in [pinch, pan, scroll, doubleTap] {
            recognizer.delegate = self
            addGestureRecognizer(recognizer)
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var policy: CanvasInputPolicy? {
        guard let workspace else { return nil }
        return CanvasInputPolicy(
            editing: editing, tool: workspace.tool, compare: workspace.compare,
            drawingInput: workspace.drawingInput)
    }

    private var canPaint: Bool { policy?.canPaint == true }

    func update(workspace: Workspace, editing: Bool, active: Bool) {
        if photoID != workspace.selectedID {
            cancelStroke()
            photoID = workspace.selectedID
            image = workspace.photo.image
        }
        self.workspace = workspace
        self.editing = editing
        isUserInteractionEnabled = active
        if !active || !canPaint || previousDrawingInput != workspace.drawingInput { cancelStroke() }
        previousDrawingInput = workspace.drawingInput
        pan.minimumNumberOfTouches = policy?.panMinimumTouches ?? 1
        doubleTap.isEnabled = policy?.fingersPaint != true
        accessibilityLabel = "\(workspace.photo.title), \(workspace.compare.rawValue)"
        accessibilityValue = workspace.viewportLabel
        accessibilityHint = "Swipe up or down to adjust zoom."
        reserveContentPan()
        setNeedsDisplay()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { reserveContentPan() }
    }

    /// Every pushed screen in the prototype stack is a photo workspace. Keep the native
    /// leading-edge pop and Back button; the full-content pop competes with review and painting.
    private func reserveContentPan() {
        var responder: UIResponder? = self
        while let current = responder {
            if let navigation = current as? UINavigationController {
                navigation.interactiveContentPopGestureRecognizer?.isEnabled = false
                return
            }
            if let controller = current as? UIViewController,
                let navigation = controller.navigationController
            {
                navigation.interactiveContentPopGestureRecognizer?.isEnabled = false
                return
            }
            responder = current.next
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if previousBounds != bounds {
            cancelStroke()
            // A recognizer's pane and centroid are valid only for the geometry it began in.
            for recognizer in [pinch, pan, scroll]
            where recognizer.state == .began || recognizer.state == .changed {
                recognizer.isEnabled = false
                recognizer.isEnabled = true
            }
            previousBounds = bounds
            setNeedsDisplay()
        }
    }

    private var panes: [CGRect] {
        if workspace?.compare == .sideBySide {
            let half = (bounds.width - 2) / 2
            return [
                CGRect(x: 0, y: 0, width: half, height: bounds.height),
                CGRect(x: half + 2, y: 0, width: half, height: bounds.height),
            ]
        }
        return [bounds]
    }

    private func pane(at location: CGPoint) -> CGRect {
        panes.first { $0.contains(location) } ?? panes[0]
    }

    override func draw(_ rect: CGRect) {
        guard let workspace, let image, let context = UIGraphicsGetCurrentContext() else { return }
        for (index, pane) in panes.enumerated() {
            let original =
                workspace.compare == .original || (workspace.compare == .sideBySide && index == 0)
            let imageRect = workspace.viewport.imageRect(in: pane, imageSize: image.size)
            context.saveGState()
            context.clip(to: pane)
            image.draw(in: imageRect)
            if !original {
                // Deliberate visual approximation of exposure for interaction research.
                let exposure = workspace.edit.exposure
                UIColor(white: exposure >= 0 ? 1 : 0, alpha: abs(exposure) * 0.09).setFill()
                context.fill(imageRect)
                if canPaint {
                    for stroke in workspace.edit.strokes {
                        draw(stroke.points, in: imageRect, alpha: 0.65)
                    }
                    draw(strokeBuffer.realPoints, in: imageRect, alpha: 0.65)
                    if !strokeBuffer.predictedPoints.isEmpty {
                        draw(
                            Array(strokeBuffer.realPoints.suffix(1)) + strokeBuffer.predictedPoints,
                            in: imageRect, alpha: 0.30)
                    }
                }
            }
            context.restoreGState()
            if workspace.compare == .sideBySide {
                let title = original ? "Original" : "Edited"
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.preferredFont(forTextStyle: .caption1),
                    .foregroundColor: UIColor.white,
                    .backgroundColor: UIColor.black.withAlphaComponent(0.8),
                ]
                (title as NSString).draw(
                    at: CGPoint(x: pane.minX + 8, y: pane.minY + 8), withAttributes: attrs)
            }
        }
    }

    private func draw(_ points: [CGPoint], in rect: CGRect, alpha: CGFloat) {
        guard let first = points.first, let context = UIGraphicsGetCurrentContext() else { return }
        context.saveGState()
        context.clip(to: rect)
        let color = UIColor.systemPink.withAlphaComponent(alpha)
        context.setStrokeColor(color.cgColor)
        context.setFillColor(color.cgColor)
        let width = rect.width * 0.025
        context.setLineWidth(width)
        context.setLineCap(.round)
        context.setLineJoin(.round)
        func position(_ point: CGPoint) -> CGPoint {
            CGPoint(x: rect.minX + point.x * rect.width, y: rect.minY + point.y * rect.height)
        }
        let start = position(first)
        if points.count == 1 {
            context.fillEllipse(
                in: CGRect(
                    x: start.x - width / 2, y: start.y - width / 2, width: width, height: width))
        } else {
            context.move(to: start)
            for point in points.dropFirst() { context.addLine(to: position(point)) }
            context.strokePath()
        }
        context.restoreGState()
    }

    override func accessibilityIncrement() {
        adjustAccessibleZoom(by: 1)
    }

    override func accessibilityDecrement() {
        adjustAccessibleZoom(by: -1)
    }

    private func adjustAccessibleZoom(by delta: CGFloat) {
        guard let workspace else { return }
        workspace.viewport.zoom = min(8, max(1, workspace.viewport.zoom + delta))
        if workspace.viewport.zoom == 1 { workspace.viewport = Viewport() }
        accessibilityValue = workspace.viewportLabel
        setNeedsDisplay()
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        (gestureRecognizer == pinch && otherGestureRecognizer == pan)
            || (gestureRecognizer == pan && otherGestureRecognizer == pinch)
    }

    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard let workspace else { return false }
        if gestureRecognizer == pan || gestureRecognizer == scroll {
            // At fit, a horizontal swipe belongs to Review only; Edit never changes assets.
            if workspace.viewport.zoom <= 1 {
                guard policy?.canReviewSwipe == true, gestureRecognizer == pan,
                    let pan = gestureRecognizer as? UIPanGestureRecognizer,
                    pan.numberOfTouches == 1
                else { return false }
                let velocity = pan.velocity(in: self)
                return abs(velocity.x) > abs(velocity.y)
            }
        }
        return true
    }

    @objc private func pinched(_ gesture: UIPinchGestureRecognizer) {
        guard let workspace, let image else { return }
        let center = gesture.location(in: self)
        switch gesture.state {
        case .began:
            cancelStroke()
            panUsedForPinch = true
            pinchPane = pane(at: center)
            priorPinchCenter = center
            gesture.scale = 1
        case .changed:
            workspace.viewport.magnify(
                by: gesture.scale, from: priorPinchCenter, to: center,
                in: pinchPane, imageSize: image.size)
            priorPinchCenter = center
            gesture.scale = 1
            accessibilityValue = workspace.viewportLabel
            setNeedsDisplay()
        default: break
        }
    }

    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        guard let workspace, let image else { return }
        switch gesture.state {
        case .began:
            cancelStroke()
            panUsedForPinch = pinch.state == .began || pinch.state == .changed
            panPane = pane(at: gesture.location(in: self))
            if workspace.viewport.zoom > 1 {
                panZoomed(gesture, workspace: workspace, image: image)
            }
        case .changed where workspace.viewport.zoom > 1,
            .ended where workspace.viewport.zoom > 1:
            panZoomed(gesture, workspace: workspace, image: image)
        case .ended
        where workspace.viewport.zoom == 1 && policy?.canReviewSwipe == true && gesture == pan
            && !panUsedForPinch:
            let delta = gesture.translation(in: self)
            if abs(delta.x) > 64 && abs(delta.x) > abs(delta.y) {
                workspace.move(delta.x < 0 ? 1 : -1)
            }
        default: break
        }
    }

    private func panZoomed(_ gesture: UIPanGestureRecognizer, workspace: Workspace, image: UIImage)
    {
        if pinch.state != .began && pinch.state != .changed {
            workspace.viewport.pan(
                by: gesture.translation(in: self), in: panPane, imageSize: image.size)
        }
        gesture.setTranslation(.zero, in: self)
        accessibilityValue = workspace.viewportLabel
        setNeedsDisplay()
    }

    @objc private func doubleTapped(_ gesture: UITapGestureRecognizer) {
        guard let workspace, let image else { return }
        let location = gesture.location(in: self)
        if workspace.viewport.zoom > 1 {
            workspace.viewport = Viewport()
        } else {
            workspace.viewport.magnify(
                by: 2, from: location, to: location,
                in: pane(at: location), imageSize: image.size)
        }
        accessibilityValue = workspace.viewportLabel
        setNeedsDisplay()
    }

    private func accepts(_ touch: UITouch) -> Bool {
        policy?.acceptsDrawing(touch.type) == true
    }

    private func normalized(_ touch: UITouch) -> CGPoint? {
        guard let workspace, let image else { return nil }
        let location = touch.preciseLocation(in: self)
        let point = workspace.viewport.sourcePoint(at: location, in: bounds, imageSize: image.size)
        guard (0...1).contains(point.x), (0...1).contains(point.y) else { return nil }
        return point
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        // A second contact cancels provisional drawing before navigation recognition.
        guard event?.allTouches?.count == 1,
            let touch = touches.first, accepts(touch), let point = normalized(touch)
        else {
            cancelStroke()
            return
        }
        drawingTouch = touch
        strokeBuffer.begin(at: point)
        setNeedsDisplay()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = drawingTouch, touches.contains(touch) else { return }
        strokeBuffer.append(
            real: (event?.coalescedTouches(for: touch) ?? [touch]).compactMap(normalized),
            predicted: (event?.predictedTouches(for: touch) ?? []).compactMap(normalized))
        setNeedsDisplay()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        guard let touch = drawingTouch, touches.contains(touch), canPaint else {
            cancelStroke()
            return
        }
        strokeBuffer.append(
            real: (event?.coalescedTouches(for: touch) ?? [touch]).compactMap(normalized),
            predicted: [])
        let stroke = strokeBuffer.finish()
        cancelStroke()
        workspace?.addStroke(stroke)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) { cancelStroke() }

    func cancelStroke() {
        drawingTouch = nil
        strokeBuffer.cancel()
        setNeedsDisplay()
    }
}
