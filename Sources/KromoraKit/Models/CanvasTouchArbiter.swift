import CoreGraphics

/// Decides which of the simultaneous touch gestures on a photo canvas owns a finger's movement:
/// a pinch zooms, a drag pans a zoomed photo, and a horizontal drag over a fitted photo moves to the
/// neighbouring photo. It holds only the state of the gestures in flight.
struct CanvasTouchArbiter: Equatable, Sendable {
    /// Fit-relative zoom above which a drag belongs to the zoomed photo.
    static let zoomedThreshold: CGFloat = 1.01
    static let minimumSwipeDistance: CGFloat = 36
    /// How much more horizontal than vertical a swipe must be.
    static let swipeAxisRatio: CGFloat = 1.35

    private var isPinching = false
    private var lastMagnification: CGFloat = 1
    /// The start of the drag in flight. A cancelled drag never reports an end, so a different start
    /// is what identifies the next one.
    private var dragStart: CGPoint?
    private var lastTranslation = CGSize.zero
    /// Set once a pinch or a pan has used the drag in flight, which can then no longer be a swipe.
    private var dragIsClaimed = false
    /// A recognized long press owns its finger until it lifts, so it neither pans nor swipes.
    private(set) var isHolding = false

    /// Takes the finger for a recognized long press. A pinch or a pan already using it wins.
    mutating func holdBegan() -> Bool {
        guard !isPinching, !dragIsClaimed else { return false }
        isHolding = true
        return true
    }

    /// The finger lifted or the touch was cancelled.
    mutating func holdEnded() {
        isHolding = false
    }

    /// Forgets a cancelled drag, which reported no end and would otherwise refuse the next hold.
    mutating func dragCancelled() {
        dragStart = nil
        lastTranslation = .zero
        dragIsClaimed = false
    }

    /// The zoom factor since the previous pinch sample.
    mutating func pinchChanged(magnification: CGFloat) -> CGFloat {
        isPinching = true
        if dragStart != nil { dragIsClaimed = true }
        let factor = magnification / max(lastMagnification, 0.001)
        lastMagnification = magnification
        return factor
    }

    /// Safe to repeat: a finished pinch is reported by both its end and its gesture state.
    mutating func pinchEnded() {
        isPinching = false
        lastMagnification = 1
    }

    /// The distance to pan for this sample, or nil when the drag does not own the photo.
    mutating func dragChanged(start: CGPoint, translation: CGSize, zoom: CGFloat) -> CGSize? {
        if start != dragStart {
            dragStart = start
            lastTranslation = .zero
            dragIsClaimed = false
        }
        let delta = CGSize(
            width: translation.width - lastTranslation.width,
            height: translation.height - lastTranslation.height
        )
        lastTranslation = translation
        if isHolding {
            dragIsClaimed = true
            return nil
        }
        if isPinching {
            dragIsClaimed = true
            return nil
        }
        guard zoom > Self.zoomedThreshold else { return nil }
        dragIsClaimed = true
        return delta
    }

    /// The number of photos to move by (+1 next, -1 previous), or nil when the drag was not a swipe.
    mutating func dragEnded(
        translation: CGSize, zoom: CGFloat, swipeAllowed: Bool
    ) -> Int? {
        let claimed = dragIsClaimed || isPinching || isHolding
        dragStart = nil
        lastTranslation = .zero
        dragIsClaimed = false
        guard swipeAllowed, !claimed, zoom <= Self.zoomedThreshold,
            abs(translation.width) >= Self.minimumSwipeDistance,
            abs(translation.width) > abs(translation.height) * Self.swipeAxisRatio
        else { return nil }
        return translation.width < 0 ? 1 : -1
    }
}
