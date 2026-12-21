import SwiftUI

struct SliderSourceAnimation: Equatable, Sendable {
    let assetID: PhotoAssetID?
    let isEnabled: Bool
    var isAwaitingDocument = false
}

/// A cubic Hermite segment lets a changing bound value retarget an in-flight presentation without
/// resetting its position or velocity. The view can keep one frame loop alive while SwiftUI sends
/// newer targets during a source change.
struct SliderValueAnimation: Equatable, Sendable {
    private(set) var startValue: Double
    private(set) var targetValue: Double
    private(set) var startTime: Double
    private(set) var duration: Double
    private(set) var startVelocity: Double

    init(from startValue: Double, to targetValue: Double, at startTime: Double, duration: Double) {
        self.startValue = startValue
        self.targetValue = targetValue
        self.startTime = startTime
        self.duration = duration
        self.startVelocity = 0
    }

    func value(at time: Double) -> Double {
        let progress = min(max((time - startTime) / duration, 0), 1)
        let progressSquared = progress * progress
        let progressCubed = progressSquared * progress
        let startWeight = 2 * progressCubed - 3 * progressSquared + 1
        let velocityWeight = progressCubed - 2 * progressSquared + progress
        let targetWeight = -2 * progressCubed + 3 * progressSquared
        return startWeight * startValue
            + velocityWeight * duration * startVelocity
            + targetWeight * targetValue
    }

    func velocity(at time: Double) -> Double {
        let progress = min(max((time - startTime) / duration, 0), 1)
        let progressSquared = progress * progress
        let startWeight = 6 * progressSquared - 6 * progress
        let velocityWeight = 3 * progressSquared - 4 * progress + 1
        let targetWeight = -6 * progressSquared + 6 * progress
        return (startWeight * startValue + targetWeight * targetValue) / duration
            + velocityWeight * startVelocity
    }

    mutating func retarget(to target: Double, at time: Double, duration: Double) {
        let currentValue = value(at: time)
        let currentVelocity = velocity(at: time)
        startValue = currentValue
        targetValue = target
        startTime = time
        self.duration = duration
        startVelocity = currentVelocity
    }
}

private struct SliderSourceAnimationKey: EnvironmentKey {
    static let defaultValue = SliderSourceAnimation(assetID: nil, isEnabled: false)
}

extension EnvironmentValues {
    var sliderSourceAnimation: SliderSourceAnimation {
        get { self[SliderSourceAnimationKey.self] }
        set { self[SliderSourceAnimationKey.self] = newValue }
    }
}
