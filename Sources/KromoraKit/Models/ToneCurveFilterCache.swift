import CoreImage
import Foundation

/// Actor-confined Core Image resource for the separable master RGB curve.
///
/// The kernel is compiled once and the curve is represented by one 1024×1 texture (16 KiB), rather
/// than by a 64³ RGBA cube (4 MiB). The table is indexed by the **sRGB-encoded** value, the domain
/// the curve graph is drawn in; the kernel converts from and to the engine's linear working space
/// and extends values outside [0, 1] with slope 1 instead of clamping them. `CIFilter`/`CIKernel`/`CIImage` are deliberately not Sendable;
/// the owning `RenderEngine` actor serializes access to this cache.
final class ToneCurveFilterCache {
    private static let sampleCount = 1024
    // Precompiled Metal kernel (Sources/KromoraKit/KromoraResources/KromoraCIKernels.ci.metal).
    private static let kernel = CIKernelLibrary.kernel(named: "applyToneCurve")

    private var curves: [LightToneCurve]?
    private var parametric: ParametricToneCurve?
    private var sampledData: Data?
    private var sampledImage: CIImage?

    func apply(_ curve: LightToneCurve, to image: CIImage) -> CIImage {
        apply(curve, red: .identity, green: .identity, blue: .identity,
              parametric: .neutral, to: image)
    }

    /// Applies the latest curve. Reusing the compiled kernel and replacing only this small texture
    /// makes curve ticks bounded by the sample count, not by the cube volume.
    func apply(_ master: LightToneCurve, red: LightToneCurve, green: LightToneCurve,
               blue: LightToneCurve, parametric: ParametricToneCurve, to image: CIImage) -> CIImage {
        let nextCurves = [master, red, green, blue]
        if curves != nextCurves || self.parametric != parametric || sampledImage == nil || sampledData == nil {
            var samples = [Float](repeating: 0, count: Self.sampleCount * 4)
            for index in 0..<Self.sampleCount {
                let offset = index * 4
                let input = Double(index) / Double(Self.sampleCount - 1)
                let masterValue = master.value(at: parametric.value(at: input))
                samples[offset] = Float(red.value(at: masterValue))
                samples[offset + 1] = Float(green.value(at: masterValue))
                samples[offset + 2] = Float(blue.value(at: masterValue))
                samples[offset + 3] = 1
            }
            sampledData = samples.withUnsafeBytes { Data($0) }
            sampledImage = sampledData.flatMap {
                CIImage(
                    bitmapData: $0, bytesPerRow: Self.sampleCount * 4 * MemoryLayout<Float>.size,
                    size: CGSize(width: Self.sampleCount, height: 1), format: .RGBAf,
                    colorSpace: nil)
            }
            curves = nextCurves
            self.parametric = parametric
        }

        guard let kernel = Self.kernel, let sampledImage else { return image }

        // `samplerCoord(image)` is in the sampler's local space. A committed crop (or any ROI)
        // leaves a non-zero CIImage origin; sampling that origin as if it were (0,0) reads empty
        // tiles and the preview goes black. Run the kernel on an origin-zero copy, then put the
        // extent back so later crop/presentation math still matches.
        let origin = image.extent.origin
        let working: CIImage
        if origin.x == 0, origin.y == 0 {
            working = image
        } else {
            working = image.transformed(
                by: CGAffineTransform(translationX: -origin.x, y: -origin.y))
        }
        // The curve is a 1024×1 lookup indexed by pixel value, not by destination position.
        // Core Image asks which region of each sampler a destination tile needs. Returning the
        // destination rect for the lookup makes any settled crop or render tile that misses
        // (0, 0, 1024, 1) sample empty texels, so that region renders black. The interactive
        // frame often still covers the texture and stays visible until the drag ends.
        let curveExtent = sampledImage.extent
        let curved =
            kernel.apply(
                extent: working.extent,
                roiCallback: { index, rect in
                    index == 0 ? rect : curveExtent
                },
                arguments: [working, sampledImage]
            ) ?? working
        if origin.x == 0, origin.y == 0 {
            return curved
        }
        return curved.transformed(
            by: CGAffineTransform(translationX: origin.x, y: origin.y))
    }

    /// Explicitly drops the texture when the source or working-space boundary is invalidated.
    func removeAll() {
        curves = nil
        parametric = nil
        sampledData = nil
        sampledImage = nil
    }

}
