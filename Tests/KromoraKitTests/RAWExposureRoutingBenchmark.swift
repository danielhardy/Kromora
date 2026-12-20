import Darwin
import XCTest

@testable import KromoraKit

/// Opt-in, window-independent `RenderEngine` cost of routing global Exposure through the decoder
/// (KRMA-1174), against the RGB exposure path it replaces for RAW. Prints first/settled/tick
/// p50/p95, cache counters and footprint per local RAW; it asserts nothing about wall-clock time.
final class RAWExposureRoutingBenchmark: XCTestCase {
    private let box = CGSize(width: 1024, height: 1024)
    private let ticks = 24

    /// What a zoomed case is dragging. `hue` is the fixed-development control: it changes only the
    /// RGB-stage mixer, so the decoder output is expected to be reused across ticks.
    private enum ZoomDrag {
        case exposure
        case hue
    }

    private func footprintMB() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    private func percentile(_ values: [Double], _ p: Double) -> Double {
        let sorted = values.sorted()
        return sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * p).rounded()))]
    }

    private func milliseconds(_ body: () async -> Void) async -> Double {
        let clock = ContinuousClock()
        let start = clock.now
        await body()
        let d = clock.now - start
        return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    private struct Run {
        var first = 0.0
        var tickP50 = 0.0
        var tickP95 = 0.0
        var settled = 0.0
        var settledRevisit = 0.0
        var peakMB = 0.0
        var constructions = 0
        var outputRequests = 0
        var developMisses = 0
        var developHits = 0
        var prefixMaterializations = 0
    }

    private func run(_ source: ImageSource, routed: Bool) async -> Run {
        let engine = RenderEngine()
        func document(_ ev: Double) -> EditDocument {
            routed
                ? EditDocument(light: LightAdjustments(exposure: ev))
                : EditDocument(adjustments: [.exposure(ev: ev)])
        }
        func request(_ ev: Double, _ quality: RenderQuality) -> RenderRequest {
            RenderRequest(source: source, document: document(ev), targetSize: box, quality: quality)
        }
        var result = Run()
        result.first = await milliseconds { _ = await engine.makeCGImage(request(0.1, .interactive)) }
        var samples: [Double] = []
        for i in 1...ticks {
            let ev = 0.1 + Double(i) * 0.08
            samples.append(await milliseconds { _ = await engine.makeCGImage(request(ev, .interactive)) })
            result.peakMB = max(result.peakMB, footprintMB())
        }
        result.tickP50 = percentile(samples, 0.5)
        result.tickP95 = percentile(samples, 0.95)
        // A value no tick rendered, so the settled frame cannot ride on an interactive output.
        result.settled = await milliseconds {
            _ = await engine.makeCGImage(request(1.37, .preview))
        }
        result.settledRevisit = await milliseconds {
            _ = await engine.makeCGImage(request(1.37, .preview))
        }
        result.peakMB = max(result.peakMB, footprintMB())
        let work = await engine.workStatistics()
        let caches = await engine.cacheStatistics()
        result.constructions = work.rawFilterConstructions
        result.outputRequests = work.rawOutputRequests
        result.developMisses = caches.developedSource.misses
        result.developHits = caches.developedSource.hits
        result.prefixMaterializations = work.processingPrefixMaterializations
        return result
    }

    /// KRMA-1180: routing now reads the file's decoder family before the first exposure frame, from a
    /// throwaway filter when no interactive session exists yet (cached per file afterwards). This
    /// prints what that read costs on its own.
    func testPrintDecoderFamilyReadCost() async throws {
        let urls = Fixtures.localRAWURLs
        guard !urls.isEmpty else { throw XCTSkip("no local RAWs; see Fixtures.localRAWURLs") }
        for url in urls {
            let source = ImageSource(url: url, nativeExtent: CGSize(width: 6000, height: 4000))
            var samples: [Double] = []
            var family = 0.0
            for _ in 0..<5 {
                samples.append(await milliseconds {
                    let state = RenderPipeline.rawFilter(for: source.backing)
                        .map(RenderEngine.InteractiveRAWFilterSession.captureCapabilities)
                    family = RAWExposureRouting.stopsPerSliderStop(decoder: state)
                })
            }
            print(
                "RAW-EXPOSURE-BENCH family-read", url.lastPathComponent, "ratio=\(family)",
                String(format: "p50=%.1fms max=%.1fms", percentile(samples, 0.5), samples.max() ?? 0))
        }
    }

    /// Standard-image inputs from the fixture folder: the JPEG control, where Exposure stays RGB and
    /// no decoder output is involved. Empty unless `KROMORA_RAW_FIXTURE_DIR` names a folder with one.
    private var controlJPEGURLs: [URL] {
        guard let folder = ProcessInfo.processInfo.environment["KROMORA_RAW_FIXTURE_DIR"] else { return [] }
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: folder, isDirectory: true), includingPropertiesForKeys: nil
        )) ?? []
        let jpegs = entries
            .filter { ["jpg", "jpeg"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        return Array(jpegs.prefix(1))
    }

    /// KRMA-1264: a decoder-changing Exposure drag at a 10% visible ROI, at the shipping interactive
    /// ceiling (36 MP of developed source) and at a 16 MP source box the ROI budget does not cap.
    /// The only variable is the decoder's output size. Prints the decoder's actual output extent (a
    /// fresh `CIRAWFilter` at the case's scale factor, next to the harness's `native × factor²` estimate),
    /// the stage split (development includes decoder output and its materialization; composition and
    /// texture are the final render), the materialization counters, and developed-source cache counters.
    /// A fixed-development Hue control and a standard JPEG control run on the same ROI. It asserts
    /// nothing about wall-clock time, and is not a visible-latency claim.
    func testPrintZoomedExposureROIDecodeCost() async throws {
        let raws = Fixtures.localRAWURLs
        let jpegs = controlJPEGURLs
        guard !raws.isEmpty || !jpegs.isEmpty else {
            throw XCTSkip("no local RAWs or JPEG control; see Fixtures.localRAWURLs")
        }
        let roiAreaFraction = 0.1
        let contrastBoxPixels = 16_000_000.0
        for url in raws + jpegs {
            let isRAW = raws.contains(url)
            let native: CGSize
            if isRAW {
                let probe = ImageSource(url: url, nativeExtent: CGSize(width: 1, height: 1))
                guard let size = RenderPipeline.rawFilter(for: probe.backing)?.nativeSize else { continue }
                native = size
            } else {
                guard let size = Fixtures.storedSize(of: url) else { continue }
                native = size
            }
            let source = ImageSource(url: url, nativeExtent: native)
            // The engine sizes its budget against the EXIF-oriented display extent, so the boxes must be
            // in display orientation too. A landscape box on a portrait-tagged RAW decodes about half the
            // area (the short axis binds), which made the first KRMA-1264 "36 MP" row decode 16 MP.
            let display = isRAW
                ? ImageDecoder.orientedDimensions(native, for: RenderPipeline.rawOrientation(for: source.backing))
                : native
            let displayPixels = Double(display.width * display.height)
            let roiSide = CGFloat(roiAreaFraction.squareRoot())
            let roi = CGRect(
                x: native.width * (1 - roiSide) / 2, y: native.height * (1 - roiSide) / 2,
                width: native.width * roiSide, height: native.height * roiSide)
            // The shipping box is the whole display frame, so the ROI budget (36 MP) binds. The
            // contrast box is scaled so its own 16 MP fit is the only limit. The preview rows decode
            // the same 36 MP with and without the ROI, to ask whether a region limits decoder work.
            func sizedBox(_ megapixels: Double) -> CGSize {
                let scale = (megapixels / displayPixels).squareRoot()
                return CGSize(width: display.width * scale, height: display.height * scale)
            }
            let cases: [(label: String, box: CGSize, quality: RenderQuality, roi: CGRect?, drag: ZoomDrag)] = [
                ("ceiling36", display, .interactive, roi, .exposure),
                ("box16", sizedBox(contrastBoxPixels), .interactive, roi, .exposure),
                ("preview36-roi", sizedBox(36_000_000), .preview, roi, .exposure),
                ("preview36-full", sizedBox(36_000_000), .preview, nil, .exposure),
                ("hue36-roi", display, .interactive, roi, .hue),
            ]
            for (label, box, quality, caseROI, drag) in cases {
                let engine = RenderEngine()
                var develop: [Double] = []
                var grade: [Double] = []
                var finalStage: [Double] = []
                var totals: [Double] = []
                var peakMB = 0.0
                func request(_ step: Double) -> RenderRequest {
                    let document: EditDocument
                    switch drag {
                    case .exposure:
                        document = EditDocument(light: LightAdjustments(exposure: step))
                    case .hue:
                        // Hue steps stay inside the mixer's range and move in the same 0.08-per-tick cadence.
                        document = EditDocument(color: ColorAdjustments(
                            mixer: ColorMixerAdjustments(red: ColorMixerChannel(hue: step * 10))))
                    }
                    var request = RenderRequest(
                        source: source, document: document,
                        targetSize: box, sourceROI: caseROI, quality: quality)
                    request.stageTraceID = UUID()
                    return request
                }
                // Decoder output the engine will ask for: the case's scale factor applied to a fresh
                // filter, read from its extent without rendering. Standard images have no decoder, so
                // their column is the requested estimate.
                let scale = request(0.1).renderScale.factor(for: display)
                let requestedPixels = displayPixels * Double(scale * scale)
                var decoderPixels = requestedPixels
                if isRAW, let filter = RenderPipeline.rawFilter(for: source.backing) {
                    filter.scaleFactor = Float(scale)
                    if let extent = filter.outputImage?.extent {
                        decoderPixels = Double(extent.width * extent.height)
                    }
                }
                func render(_ step: Double) async -> (total: Double, stages: RenderStageTimings?) {
                    let r = request(step)
                    let clock = ContinuousClock()
                    let start = clock.now
                    _ = await engine.makeCIImage(r)
                    let d = clock.now - start
                    let total = Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
                    let stages = await engine.takeStageTiming(id: r.stageTraceID!)
                    peakMB = max(peakMB, footprintMB())
                    return (total, stages)
                }
                // Cold: a fresh engine's first render, with filter construction and the first decode.
                // It is reported on its own; the p50/p95 below are warm ticks only.
                let coldTotal = await render(0.1).total
                for i in 1...ticks {
                    let result = await render(0.1 + Double(i) * 0.08)
                    totals.append(result.total)
                    if let s = result.stages {
                        develop.append((s.development ?? 0) * 1000)
                        grade.append((s.grade ?? 0) * 1000)
                        let composition = (s.composition ?? 0) + (s.texture ?? 0)
                        finalStage.append(composition * 1000)
                    }
                }
                let work = await engine.workStatistics()
                let caches = await engine.cacheStatistics()
                print(
                    "KRMA-1264-BENCH", url.lastPathComponent, label,
                    String(format: "native=%.0fx%.0f requestedMP=%.1f decoderMP=%.1f visibleMP=%.2f",
                           native.width, native.height, requestedPixels / 1e6, decoderPixels / 1e6,
                           decoderPixels * roiAreaFraction / 1e6),
                    String(format: "cold=%.1fms warm total p50=%.1fms p95=%.1fms", coldTotal,
                           percentile(totals, 0.5), percentile(totals, 0.95)),
                    String(format: "develop p50=%.1f p95=%.1fms grade p50=%.1fms final p50=%.1f p95=%.1fms",
                           percentile(develop, 0.5), percentile(develop, 0.95), percentile(grade, 0.5),
                           percentile(finalStage, 0.5), percentile(finalStage, 0.95)),
                    String(format: "footprint=%.0fMB", peakMB),
                    "rawOutputs=\(work.rawOutputRequests) materializations=\(work.processingPrefixMaterializations)",
                    "materializationBudgetSkips=\(work.materializationBudgetSkips)",
                    "developedSource hit/miss=\(caches.developedSource.hits)/\(caches.developedSource.misses)")
            }
        }
    }

    func testPrintInteractiveCostComparison() async throws {
        let urls = Fixtures.localRAWURLs
        guard !urls.isEmpty else { throw XCTSkip("no local RAWs; see Fixtures.localRAWURLs") }
        for url in urls {
            let source = ImageSource(url: url, nativeExtent: CGSize(width: 6000, height: 4000))
            for routed in [false, true] {
                let r = await run(source, routed: routed)
                print(
                    "RAW-EXPOSURE-BENCH",
                    url.lastPathComponent, routed ? "decoder" : "rgb    ",
                    String(format: "first=%.0fms tick p50=%.1fms p95=%.1fms settled=%.0fms (cached %.0fms) footprint=%.0fMB", r.first, r.tickP50, r.tickP95, r.settled, r.settledRevisit, r.peakMB),
                    "filters=\(r.constructions) rawOutputs=\(r.outputRequests) developedSource hit/miss=\(r.developHits)/\(r.developMisses) prefixMaterializations=\(r.prefixMaterializations)")
            }
        }
    }
}
