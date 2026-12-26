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

/// Keeps prediction transient and replaces it as soon as real samples arrive.
struct MaskPointerSampleBuffer: Sendable, Equatable {
    private(set) var actual: [MaskNativePointerSample] = []
    private(set) var predicted: [MaskNativePointerSample] = []

    mutating func replace(
        actual newActual: [MaskNativePointerSample],
        predicted newPredicted: [MaskNativePointerSample] = []
    ) {
        actual.append(contentsOf: newActual.filter { !$0.isPredicted })
        predicted = newPredicted.map {
            MaskNativePointerSample(
                point: $0.point, pressure: $0.pressure, time: $0.time, isPredicted: true)
        }
    }

    mutating func clear() {
        actual = []
        predicted = []
    }
}

enum MobileDrawingPolicy: Sendable, Equatable {
    case fingerAndPencil
    case pencilOnly

    func draws(isPencil: Bool) -> Bool {
        self == .fingerAndPencil || isPencil
    }
}
