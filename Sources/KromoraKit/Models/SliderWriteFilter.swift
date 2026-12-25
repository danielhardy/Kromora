/// Which of the iOS system slider's writes are real adjustments.
///
/// The system slider writes its own value back on a touch that moves nothing, and on a double tap
/// it does so after the reset has run. Storing the first would turn a decoder seed (an as-shot white
/// balance) into an edit; storing the second would undo the reset. It works in `Float`, so equality
/// is within a tolerance far below anything a finger can move.
struct SliderWriteFilter: Equatable, Sendable {
    /// What the slider held when a reset replaced it, until a real write or the gesture's end.
    private var replaced: Double?

    mutating func didReset(from value: Double) { replaced = value }

    mutating func editingEnded() { replaced = nil }

    mutating func accepts(
        _ proposed: Double, current: Double, in range: ClosedRange<Double>
    ) -> Bool {
        let tolerance = (range.upperBound - range.lowerBound) * 1e-6
        if abs(proposed - current) <= tolerance { return false }
        if let replaced, abs(proposed - replaced) <= tolerance { return false }
        replaced = nil
        return true
    }
}
