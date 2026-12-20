import CoreImage
import Foundation
import Metal
import QuartzCore
import XCTest

@testable import KromoraKit

/// Windowless, opt-in paired measurement of the presentation work ahead of a draw (KRMA-1267).
///
/// Each frame is an engine-completed texture from `RenderEngine.makeCIImage`, so `present` adopts it
/// directly, as the shipping path does. The frame is then drawn through `commitRetainedTextureRender`,
/// and its histogram sample is encoded after that draw, as `PreviewSurfaceView.Coordinator.draw` does
/// after commit. There is no window. `displayViewInWindowOverride` tells the surface that its view
/// would draw, so the sample waits for the draw. A build without draw-first sampling queues its sample
/// inside `present` instead, and the same file measures both.
///
/// Per frame, the stages are timed in order, and every command buffer is drained before the next frame:
///
/// - `pre_draw`: `present` through a marker that completes after all queued presentation work. This is
///   the work the presenter queues ahead of the drawable.
/// - `present_cpu`: the `present` call alone.
/// - `draw_cpu`: encoding and committing the draw.
/// - `post_draw_sample_cpu`: encoding the deferred histogram sample after the draw.
/// - `cycle`: `present` through completion of the draw and its sample.
/// - `draw_gpu`: the draw command buffer's own GPU time.
///
/// Each destination is a separate series. The `cold` phase is the first 30 presents, with no warm-up
/// discarded, so it includes first-use Core Image and Metal setup. The `warm` phase is the rest. Both
/// phases run the same frames in the same order. Destinations are 1200 × 900, 1:1 with the engine frame
/// so no mip level is read, and 600 × 450, minified 2× so the mip chain is read.
///
/// Run the paired A/B against two builds of the same test bundle, one series at a time, with nothing else
/// building:
///
/// ```
/// swift test -c release --filter NoSuchTestForCompileOnly   # compile the release bundle once
/// KROMORA_HISTOGRAM_BENCHMARK=1 KROMORA_RAW_FIXTURE_DIR=<folder> KROMORA_HISTOGRAM_BENCHMARK_FRAMES=400 \
///   swift test -c release --skip-build --filter PreviewHistogramPresentationBenchmark
/// ```
///
/// The baseline tree (before draw-first sampling) needs two inert hooks so this file compiles against it:
/// `displayViewInWindowOverride` and `encodeDeferredPresentationHistogramSample()`. Production code in that
/// tree never reads them. The RAW scenario needs `KROMORA_RAW_FIXTURE_DIR` or the gitignored
/// `realworldtest/` folder. Without one, only the generated JPEG scenario runs, and the output says so.
@MainActor
final class PreviewHistogramPresentationBenchmark: XCTestCase {
    private enum BenchmarkError: Error {
        case renderFailed(String)
        case presentFailed
        case drawFailed
    }

    /// Distinct exposure values, so each frame is a new engine texture and a new revision.
    private static let exposureRamp: [Double] = (0..<8).map { 0.15 * Double($0) }
    private static let destinations: [CGSize] = [
        CGSize(width: 1200, height: 900),
        CGSize(width: 600, height: 450),
    ]

    private struct Sample {
        var presentCPU: [Double] = []
        var preDraw: [Double] = []
        var drawCPU: [Double] = []
        var postDrawSampleCPU: [Double] = []
        var cycle: [Double] = []
        var drawGPU: [Double] = []
    }

    private enum Scenario: String {
        case jpeg
        case rawMasked = "raw-masked"
    }

    func testPresentationAheadOfDrawBenchmark() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["KROMORA_HISTOGRAM_BENCHMARK"] != nil,
            "set KROMORA_HISTOGRAM_BENCHMARK=1 to run the windowless presentation measurement")
        let environment = ProcessInfo.processInfo.environment
        let frames = max(
            40, min(Int(environment["KROMORA_HISTOGRAM_BENCHMARK_FRAMES"] ?? "") ?? 400, 4_000))
        let coldFrames = 30
        let directory = try Fixtures.makeTempDirectory("HistogramPresentationBenchmark")
        defer { try? FileManager.default.removeItem(at: directory) }

        let engine = RenderEngine()
        let jpegURL = try Fixtures.writeGradientJPEG(
            width: 4032, height: 3024, orientation: 1, named: "histogram-benchmark.jpg",
            in: directory)
        let jpegSource = ImageSource(
            url: jpegURL, nativeExtent: try XCTUnwrap(Fixtures.storedSize(of: jpegURL)))
        var scenarios: [(Scenario, ImageSource)] = [(.jpeg, jpegSource)]
        if let rawURL = Fixtures.localRAWURLs.first, let size = Fixtures.storedSize(of: rawURL) {
            scenarios.append((.rawMasked, ImageSource(url: rawURL, nativeExtent: size)))
        }

        for (scenario, source) in scenarios {
            let frameImages = try await renderFrames(
                engine: engine, source: source, scenario: scenario)
            for destination in Self.destinations {
                let series = try measure(
                    frameImages: frameImages, destination: destination,
                    frames: frames, coldFrames: coldFrames)
                report(series.cold, phase: "cold", scenario: scenario, destination: destination)
                report(series.warm, phase: "warm", scenario: scenario, destination: destination)
            }
        }
        if scenarios.count == 1 {
            print("PREVIEW_HISTOGRAM_BENCHMARK raw-masked skipped=no-raw-fixture")
        }
    }

    /// Engine frames for the ramp, rendered before any timing so engine work is excluded.
    private func renderFrames(
        engine: RenderEngine, source: ImageSource, scenario: Scenario
    ) async throws -> [CIImage] {
        var images: [CIImage] = []
        for (index, value) in Self.exposureRamp.enumerated() {
            let request = RenderRequest(
                source: source,
                assetID: PhotoAnalysisCoordinator.assetID(for: source),
                document: Self.document(for: scenario, value: value),
                targetSize: Self.destinations[0],
                quality: .interactive,
                output: .raster,
                space: .sRGB,
                requestRevision: UInt64(index + 1)
            )
            guard let image = await engine.makeCIImage(request) else {
                throw BenchmarkError.renderFailed("\(scenario.rawValue) value \(value)")
            }
            guard CompletedFrameTexture.texture(of: image) != nil else {
                throw BenchmarkError.renderFailed(
                    "\(scenario.rawValue) produced no completed engine texture")
            }
            images.append(image)
        }
        return images
    }

    private static func document(for scenario: Scenario, value: Double) -> EditDocument {
        var document = EditDocument()
        switch scenario {
        case .jpeg:
            document.light.exposure = value
        case .rawMasked:
            // A gradient-masked local exposure keeps the stack on the masked path, as the
            // retained RAW frame would be on a masked edit.
            document.localAdjustments = [
                LocalAdjustmentLayer(
                    components: [MaskComponent(source: .linear(LinearGradientDefinition()))],
                    adjustments: LocalAdjustments(exposure: value)
                )
            ]
        }
        return document
    }

    /// One series for one destination. The first `coldFrames` presents are the cold phase: they start
    /// with no warm-up discarded, so they include first-use Core Image and Metal setup. Everything
    /// after them is the warm phase. Both phases run the same frames in the same order.
    private func measure(
        frameImages: [CIImage], destination: CGSize, frames: Int, coldFrames: Int
    ) throws -> (cold: Sample, warm: Sample) {
        let surface = PreviewSurface()
        surface.displayViewInWindowOverride = true
        let coordinator = PreviewSurfaceView.Coordinator()
        let queue = RenderEngine.presentationQueue
        var cold = Sample()
        var warm = Sample()

        func drain() throws {
            guard let marker = queue.makeCommandBuffer() else { throw BenchmarkError.drawFailed }
            marker.commit()
            marker.waitUntilCompleted()
        }

        for index in 0..<(coldFrames + frames) {
            let image = frameImages[index % frameImages.count]
            let start = CACurrentMediaTime()
            guard surface.present(image, space: .sRGB) else { throw BenchmarkError.presentFailed }
            let presented = CACurrentMediaTime()
            try drain()
            let preDraw = CACurrentMediaTime()
            guard
                let render = coordinator.commitRetainedTextureRender(
                    surface: surface, navigation: CanvasNavigation(),
                    destinationSize: destination)
            else { throw BenchmarkError.drawFailed }
            let drawn = CACurrentMediaTime()
            surface.encodeDeferredPresentationHistogramSample()
            let sampled = CACurrentMediaTime()
            try drain()
            render.commandBuffer.waitUntilCompleted()
            let end = CACurrentMediaTime()
            guard render.commandBuffer.status == .completed else {
                throw BenchmarkError.drawFailed
            }
            let gpuStart = render.commandBuffer.gpuStartTime
            let gpuEnd = render.commandBuffer.gpuEndTime
            let gpuMS = gpuEnd > gpuStart ? (gpuEnd - gpuStart) * 1_000 : nil

            func record(into sample: inout Sample) {
                sample.presentCPU.append((presented - start) * 1_000)
                sample.preDraw.append((preDraw - start) * 1_000)
                sample.drawCPU.append((drawn - preDraw) * 1_000)
                sample.postDrawSampleCPU.append((sampled - drawn) * 1_000)
                sample.cycle.append((end - start) * 1_000)
                if let gpuMS { sample.drawGPU.append(gpuMS) }
            }
            if index < coldFrames {
                record(into: &cold)
            } else {
                record(into: &warm)
            }
        }
        return (cold, warm)
    }

    private func report(
        _ sample: Sample, phase: String, scenario: Scenario, destination: CGSize
    ) {
        func percentile(_ values: [Double], _ p: Double) -> Double {
            let sorted = values.sorted()
            guard !sorted.isEmpty else { return .nan }
            return sorted[min(sorted.count - 1, Int(Double(sorted.count - 1) * p))]
        }
        func format(_ value: Double) -> String { String(format: "%.4f", value) }
        let output = [
            "scenario": scenario.rawValue,
            "phase": phase,
            "destination": "\(Int(destination.width))x\(Int(destination.height))",
            "frames": String(sample.cycle.count),
            "present_cpu_p50_ms": format(percentile(sample.presentCPU, 0.50)),
            "pre_draw_p50_ms": format(percentile(sample.preDraw, 0.50)),
            "pre_draw_p95_ms": format(percentile(sample.preDraw, 0.95)),
            "draw_cpu_p50_ms": format(percentile(sample.drawCPU, 0.50)),
            "post_draw_sample_cpu_p50_ms": format(percentile(sample.postDrawSampleCPU, 0.50)),
            "cycle_p50_ms": format(percentile(sample.cycle, 0.50)),
            "cycle_p95_ms": format(percentile(sample.cycle, 0.95)),
            "draw_gpu_p50_ms": sample.drawGPU.isEmpty
                ? "unavailable" : format(percentile(sample.drawGPU, 0.50)),
        ].map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " ")
        print("PREVIEW_HISTOGRAM_BENCHMARK \(output)")
    }
}
