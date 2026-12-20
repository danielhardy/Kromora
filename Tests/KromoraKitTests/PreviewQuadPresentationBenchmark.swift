import CoreImage
import Foundation
import Metal
import QuartzCore
import XCTest

@testable import KromoraKit

/// Windowless, opt-in measurement of the retained-texture quad encode path (KRMA-1210).
///
/// Every frame goes through `commitRetainedTextureRender`, the same encoder that draws the
/// drawable, into an offscreen target. There is no window, no drawable and no presentation
/// callback, so the numbers are CPU encode-and-commit time and GPU time for an identical sequence
/// of frames. Run it as a paired A/B against two builds of the same test bundle:
///
/// ```
/// swift test -c release --filter NoSuchTestForCompileOnly   # compile the release bundle once
/// KROMORA_QUAD_BENCHMARK=1 swift test -c release --skip-build --filter PreviewQuadPresentationBenchmark
/// ```
///
/// The CPU figure includes the offscreen target texture and command-buffer creation, which both
/// builds share; the difference between builds is the per-quad encode path. Allocation counts are
/// not read here: this file must compile against the pre-change and post-change sources alike.
@MainActor
final class PreviewQuadPresentationBenchmark: XCTestCase {
    private enum BenchmarkError: Error {
        case presentationTimedOut
        case renderFailed
    }

    func testRetainedQuadEncodeBenchmark() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["KROMORA_QUAD_BENCHMARK"] != nil,
            "set KROMORA_QUAD_BENCHMARK=1 to run the windowless quad encode measurement")
        let environment = ProcessInfo.processInfo.environment
        let frames = max(
            50, min(Int(environment["KROMORA_QUAD_BENCHMARK_FRAMES"] ?? "") ?? 600, 5_000))
        let warmups = 30
        let side = CGSize(width: 1600, height: 1200)
        let device = RenderEngine.presentationDevice

        let surface = PreviewSurface()
        let image = CIImage(cgImage: try Fixtures.makeGradientCGImage(width: 1600, height: 1200))
        XCTAssertTrue(surface.present(image))
        _ = try await waitForPresentationTexture(surface)

        let coordinator = PreviewSurfaceView.Coordinator()
        // Alternate a fit frame and a 2× frame so each sample has a different quad transform.
        var fit = CanvasNavigation()
        fit.setZoom(1)
        var zoomed = CanvasNavigation()
        zoomed.setZoom(2)
        func navigation(for index: Int) -> CanvasNavigation {
            index.isMultiple(of: 2) ? fit : zoomed
        }

        /// `inFlightBytes` is the device allocation growth between the start of a frame and its
        /// commit. Per-quad buffers live from encode until the command buffer completes, so the
        /// sample is taken before the wait. The offscreen target is inside that growth for every
        /// build, so compare builds by difference, not by absolute value.
        func renderFrame(_ index: Int) throws
            -> (cpuMS: Double, gpuMS: Double?, inFlightBytes: Int)
        {
            let allocatedBefore = device.currentAllocatedSize
            let start = CACurrentMediaTime()
            guard
                let render = coordinator.commitRetainedTextureRender(
                    surface: surface, navigation: navigation(for: index),
                    destinationSize: side)
            else { throw BenchmarkError.renderFailed }
            let cpuMS = (CACurrentMediaTime() - start) * 1_000
            let inFlightBytes = device.currentAllocatedSize - allocatedBefore
            render.commandBuffer.waitUntilCompleted()
            guard render.commandBuffer.status == .completed else {
                throw BenchmarkError.renderFailed
            }
            let gpuStart = render.commandBuffer.gpuStartTime
            let gpuEnd = render.commandBuffer.gpuEndTime
            let gpuMS = gpuEnd > gpuStart ? (gpuEnd - gpuStart) * 1_000 : nil
            return (cpuMS, gpuMS, inFlightBytes)
        }

        for index in 0..<warmups {
            _ = try renderFrame(index)
        }

        var inFlightSamples: [Int] = []
        var cpuSamples: [Double] = []
        var gpuSamples: [Double] = []
        cpuSamples.reserveCapacity(frames)
        gpuSamples.reserveCapacity(frames)
        inFlightSamples.reserveCapacity(frames)
        for index in 0..<frames {
            let sample = try renderFrame(index)
            cpuSamples.append(sample.cpuMS)
            inFlightSamples.append(sample.inFlightBytes)
            if let gpuMS = sample.gpuMS { gpuSamples.append(gpuMS) }
        }

        func percentile(_ values: [Double], _ p: Double) -> Double {
            let sorted = values.sorted()
            return sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))]
        }
        let output = [
            "scenario": "retained-quad-encode-windowless",
            "destination": "\(Int(side.width))x\(Int(side.height))",
            "source": "1600x1200 generated gradient",
            "navigations": "fit and 2x alternating",
            "quads_per_frame": "1",
            "warmup_frames": String(warmups),
            "frames": String(cpuSamples.count),
            "cpu_encode_commit_p50_ms": String(format: "%.4f", percentile(cpuSamples, 0.50)),
            "cpu_encode_commit_p95_ms": String(format: "%.4f", percentile(cpuSamples, 0.95)),
            "cpu_encode_commit_mean_ms": String(
                format: "%.4f", cpuSamples.reduce(0, +) / Double(cpuSamples.count)),
            "gpu_p50_ms": gpuSamples.isEmpty
                ? "unavailable" : String(format: "%.4f", percentile(gpuSamples, 0.50)),
            "gpu_p95_ms": gpuSamples.isEmpty
                ? "unavailable" : String(format: "%.4f", percentile(gpuSamples, 0.95)),
            "in_flight_alloc_p50_bytes": String(
                format: "%.0f", percentile(inFlightSamples.map(Double.init), 0.50)),
            "in_flight_alloc_max_bytes": String(inFlightSamples.max() ?? 0),
        ].map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " ")
        print("QUAD_PRESENTATION_BENCHMARK \(output)")
    }

    private func waitForPresentationTexture(_ surface: PreviewSurface) async throws -> MTLTexture {
        for _ in 0..<2_000 {
            if let texture = surface.presentationTexture {
                return texture
            }
            try await Task.sleep(nanoseconds: 2_000_000)
        }
        throw BenchmarkError.presentationTimedOut
    }
}
