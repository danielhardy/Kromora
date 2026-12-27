import CoreGraphics
import Foundation

/// Platform-neutral input values shared by the AppKit and UIKit canvas surfaces.
enum MaskNativePointerEvent: Sendable {
    case moved([MaskNativePointerSample])
    case began([MaskNativePointerSample])
    case dragged([MaskNativePointerSample])
    case ended(MaskNativePointerSample?)
    case cancelled
    case exited
    case scrolled(MaskNativeScroll)
    case magnified(MaskNativeMagnification)
    case translated(MaskNativeTranslation)
}

struct MaskNativeTranslation: Sendable {
    let point: CGPoint
    let delta: CGSize
}

struct MaskNativeScroll: Sendable {
    let point: CGPoint
    let deltaY: Double
    let isPrecise: Bool
    let isOptionDown: Bool
}

struct MaskNativeMagnification: Sendable {
    let point: CGPoint
    let factor: Double
    let phase: Phase

    enum Phase: Sendable { case began, changed, ended }
}

struct MaskNativePointerSample: Sendable, Equatable {
    let point: CGPoint
    let pressure: Double?
    let time: TimeInterval
    let isPredicted: Bool

    init(point: CGPoint, pressure: Double?, time: TimeInterval, isPredicted: Bool = false) {
        self.point = point
        self.pressure = pressure
        self.time = time
        self.isPredicted = isPredicted
    }
}

/// Durable gesture handlers must use only actual UIKit samples. Predictions are a replaceable UI preview.
extension MaskNativePointerEvent {
    var actualSamples: [MaskNativePointerSample] {
        switch self {
        case .moved(let samples), .began(let samples), .dragged(let samples):
            return samples.filter { !$0.isPredicted }
        case .ended(let sample):
            return sample.map { $0.isPredicted ? [] : [$0] } ?? []
        case .cancelled, .exited, .scrolled, .magnified, .translated:
            return []
        }
    }
}

enum MobileDrawingPolicy: Sendable, Equatable {
    case fingerAndPencil
    case pencilOnly

    func draws(isPencil: Bool) -> Bool {
        self == .fingerAndPencil || isPencil
    }
}
