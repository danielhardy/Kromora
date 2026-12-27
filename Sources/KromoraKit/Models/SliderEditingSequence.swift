/// Repairs the editing callbacks of the iOS 26 `Slider`. A short drag can report `false` and then
/// `true` a few milliseconds apart at touch down, and nothing when the finger lifts. Taken
/// literally, that opens an undo group that nothing closes.
struct SliderEditingSequence: Equatable, Sendable {
    /// A `true` this soon after an unmatched `false` is the inverted pair, not a second gesture.
    static let inversionWindow: Duration = .milliseconds(100)
    /// How long the value writes of a drag with no end stay quiet before it is closed.
    static let settleDelay: Duration = .milliseconds(600)

    private var unmatchedEnd: ContinuousClock.Instant?
    /// Set for a drag that will report no end: the caller closes it once its writes settle.
    private(set) var endsWhenSettled = false

    /// Records one callback from the control. `isEditing` is whether the caller has an edit open.
    mutating func report(_ editing: Bool, isEditing: Bool, at now: ContinuousClock.Instant) {
        if editing {
            endsWhenSettled = unmatchedEnd.map { now - $0 < Self.inversionWindow } ?? false
            unmatchedEnd = nil
        } else {
            endsWhenSettled = false
            unmatchedEnd = isEditing ? nil : now
        }
    }
}
