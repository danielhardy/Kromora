import CoreImage
import Foundation
import Metal
import XCTest
@testable import KromoraKit

/// Windowless replay of the live-edit render path (KRMA-1262).
///
/// Each case drives the shipping `RenderEngine.makeCIImage` with a monotonic ramp of distinct
/// control values, the way a drag does, on a fresh engine. The first pass is cold: it includes
/// development, the first mask resolution, and any cache fill. The second pass repeats the same
/// values on the same engine and is warm. Every value is then rendered to a Metal texture so the
/// presented pixels are paid for on the GPU, and the completion time is taken from the command
/// buffer's own clock.
///
/// Opt-in and not an assertion: set `KROMORA_LIVE_EDIT_REPLAY=1`. Publishable numbers need a Release
/// build on a quiet machine:
///
///     KROMORA_LIVE_EDIT_REPLAY=1 swift test -c release --filter LiveEditReleaseReplayTests
///
/// Set `KROMORA_LIVE_EDIT_REPLAY_FIXTURES` (for example `jpeg-4032x3024,jpeg-portrait-1600x1066`)
/// and `KROMORA_LIVE_EDIT_REPLAY_VIEWS` (`fit`, `zoom100`) to measure only the named rows, and
/// `KROMORA_LIVE_EDIT_REPLAY_CASES` (case labels such as `exposure/none`) to measure one case per
/// process. Unset means every row.
///
/// Set `KROMORA_LIVE_EDIT_REPLAY_LOOK_SIZE` (default 33) to size the identity Look used by `+look`
/// cases; 65 is the largest cube the app accepts (KRMA-1268 used it for the expensive-Look rows).
///
/// Set `KROMORA_LIVE_EDIT_REPLAY_OUTPUT=<path>` to also write the rows as JSON. Camera RAW and
/// linear DNG come from `Fixtures.localRAWURLs` (`realworldtest/` or `KROMORA_RAW_FIXTURE_DIR`) and
/// are reported as missing when no local files exist. Set `KROMORA_LIVE_EDIT_SUBJECTLESS_RAW` to
/// comma-separated fixture filenames known to have no detectable subject; semantic cases for those
/// files are reported as skipped. Nothing is committed.
final class LiveEditReleaseReplayTests: XCTestCase {

    private static let viewport = CGSize(width: 1600, height: 1200)
    private static let valuesPerPass = 12
    private static let stageTimingEnabled = ProcessInfo.processInfo.environment["KROMORA_STAGE_TIMING"] != "0"

    private enum View: String, CaseIterable {
        /// The whole frame scaled into the preview box.
        case fit
        /// A centred 1:1 crop of the preview box, the zoom-to-100% case.
        case zoom100
    }

    private enum Control: String {
        case exposure, localExposure, hue, textureUp, textureDown
        /// Grain is downstream of the prefix, so a grain-only tick must never move it.
        case grain
        /// Plain RAW decoder exposure. It changes the developed source, not a processing prefix.
        case decoderExposure
        /// Local Exposure on the last gradient layer of a deep stack, so every earlier layer sits
        /// between the grade and the edit (KRMA-1266).
        case localExposureLast
        /// Local Texture on the first and last gradient layers of a deep stack (KRMA-1266).
        case localTexture, localTextureLast
        /// A changing mask: the gradient of the last (or first) layer moves on every tick, and its
        /// exposure stays fixed. Moving the last layer leaves the earlier layers unchanged; moving the
        /// first changes an earlier layer on every tick (KRMA-1266).
        case maskMoveLast, maskMoveFirst

        /// A monotonic ramp of distinct values, so no two frames in a pass are identical.
        var ramp: [Double] {
            let steps = Double(LiveEditReleaseReplayTests.valuesPerPass)
            return (1...LiveEditReleaseReplayTests.valuesPerPass).map { step in
                let fraction = Double(step) / steps
                switch self {
                case .exposure, .localExposure, .localExposureLast: return 1.2 * fraction
                case .hue: return 60 * fraction
                case .textureUp: return 60 * fraction
                case .textureDown: return -60 * fraction
                case .grain: return 100 * fraction
                case .decoderExposure: return 1.2 * fraction
                case .localTexture, .localTextureLast: return 60 * fraction
                case .maskMoveLast, .maskMoveFirst: return fraction
                }
            }
        }
    }

    private enum Mask: String {
        case none, gradient, semantic, mixed
        /// Four gradient layers, so the processing stack is deep as well as wide.
        case deep
        /// The deep stack with only the last layer visible. Its earlier layers are present but
        /// identity, so they add no mask or adjustment work. Measured against `deep`, the
        /// difference is the work the earlier layers add to a last-layer edit (KRMA-1266).
        case lastLayerOnly

        var hasGradient: Bool { self == .gradient || self == .mixed }
        var hasSemantic: Bool { self == .semantic || self == .mixed }
        var gradientLayerCount: Int { self == .deep || self == .lastLayerOnly ? 4 : (hasGradient ? 1 : 0) }
    }

    private struct Case {
        let control: Control
        let mask: Mask
        let look: Bool

        var label: String { "\(control.rawValue)/\(mask.rawValue)\(look ? "+look" : "")" }
    }

    /// The matrix is the one the ticket lists: global controls with no mask, a gradient, a cold
    /// and warm semantic subject, and a mixed stack, plus local controls where a mask exists, and a
    /// Look stack. Cold and warm passes are produced for every case.
    private static let cases: [Case] = [
        Case(control: .exposure, mask: .none, look: false),
        Case(control: .hue, mask: .none, look: false),
        Case(control: .textureUp, mask: .none, look: false),
        Case(control: .textureDown, mask: .none, look: false),
        Case(control: .exposure, mask: .none, look: true),
        Case(control: .textureUp, mask: .none, look: true),
        Case(control: .textureDown, mask: .none, look: true),
        Case(control: .hue, mask: .none, look: true),
        Case(control: .exposure, mask: .gradient, look: false),
        Case(control: .exposure, mask: .semantic, look: false),
        Case(control: .exposure, mask: .mixed, look: false),
        Case(control: .localExposure, mask: .gradient, look: false),
        Case(control: .localExposure, mask: .semantic, look: false),
        Case(control: .localExposure, mask: .mixed, look: false),
        Case(control: .hue, mask: .semantic, look: false),
        Case(control: .textureUp, mask: .semantic, look: false),
        Case(control: .textureDown, mask: .semantic, look: false),
        Case(control: .exposure, mask: .deep, look: false),
        // KRMA-1266: first vs last layer of the deep stack, the single-gradient control, the
        // last layer alone (prior-layer work removed), and global Hue over the same fixed masks.
        Case(control: .localExposure, mask: .deep, look: false),
        Case(control: .localExposureLast, mask: .deep, look: false),
        Case(control: .localExposureLast, mask: .lastLayerOnly, look: false),
        Case(control: .localTexture, mask: .deep, look: false),
        Case(control: .localTextureLast, mask: .deep, look: false),
        Case(control: .hue, mask: .deep, look: false),
        // Changing masks (KRMA-1266): the single gradient, the last layer of the deep stack (earlier
        // layers unchanged, so the snapshot can serve), and the first layer (an earlier layer moves).
        Case(control: .maskMoveLast, mask: .gradient, look: false),
        Case(control: .maskMoveLast, mask: .deep, look: false),
        Case(control: .maskMoveFirst, mask: .deep, look: false),
        Case(control: .grain, mask: .none, look: false),
        Case(control: .decoderExposure, mask: .none, look: false),
    ]

    private struct Row: Encodable {
        let fixture: String
        let view: String
        let caseLabel: String
        let pass: String
        let values: Int
        let failures: Int
        let effectivePixels: Int
        let cpuMS: Stats
        let gpuMS: Stats
        let finalMS: Stats
        let developmentMS: Stats
        let gradeMS: Stats
        let masksMS: Stats
        let compositionMS: Stats
        let textureMS: Stats
        let prefixSubmissionsPerValue: Double
        /// Prefix results read back to the CPU per value. A readback waits for the GPU on the
        /// calling thread, so it is the part of the CPU column that is really GPU time.
        let prefixCPUReadbacksPerValue: Double
        let materializationBudgetSkips: Int
        let prefixCacheHits: Int
        let prefixCacheMisses: Int
        let localMaskCacheHits: Int
        let localMaskCacheMisses: Int
        /// Absolute `phys_footprint` at the start, end and peak of the pass, in MB. Compare these only
        /// within one process and one case: the start of a warm pass carries what the cold pass kept
        /// (for example cached prefixes), so the peak delta is relative to that start, not to zero.
        let footprintStartMB: Double
        let footprintEndMB: Double
        let footprintPeakMB: Double
        let footprintPeakDeltaMB: Double
    }

    private struct Stats: Encodable {
        let p50: Double?
        let p95: Double?
        let maximum: Double?

        init(_ values: [Double]) {
            let sorted = values.sorted()
            func rank(_ p: Double) -> Double? {
                guard !sorted.isEmpty else { return nil }
                return sorted[min(max(Int((p * Double(sorted.count)).rounded(.up)) - 1, 0), sorted.count - 1)]
            }
            p50 = rank(0.50)
            p95 = rank(0.95)
            maximum = sorted.last
        }
    }

    func testReleaseReplayRecordsColdAndWarmLiveEditCostsWithoutAWindow() async throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["KROMORA_LIVE_EDIT_REPLAY"] == "1",
            "opt-in: set KROMORA_LIVE_EDIT_REPLAY=1 (publishable numbers need a Release build)"
        )
        let directory = try Fixtures.makeTempDirectory("LiveEditReplay")
        defer { try? FileManager.default.removeItem(at: directory) }

        let look = try Self.makeLook(in: directory)
        var sources: [(name: String, source: ImageSource, hasSubject: Bool)] = []
        if let jpeg = try Self.generatedSource(format: .jpeg, in: directory) {
            sources.append(("jpeg-4032x3024", jpeg, false))
        }
        if let heic = try Self.generatedSource(format: .heic, in: directory) {
            sources.append(("heic-4032x3024", heic, false))
        }
        if let portrait = Self.committedPortrait() {
            sources.append(("jpeg-portrait-1600x1066", portrait, true))
        }
        let subjectlessRAW = Set((ProcessInfo.processInfo.environment["KROMORA_LIVE_EDIT_SUBJECTLESS_RAW"] ?? "")
            .split(separator: ",").map(String.init))
        for url in Fixtures.localRAWURLs {
            guard let size = Fixtures.storedSize(of: url) else { continue }
            sources.append((
                "raw-\(url.pathExtension.lowercased())-\(Int(size.width))x\(Int(size.height))",
                ImageSource(url: url, nativeExtent: size), !subjectlessRAW.contains(url.lastPathComponent)
            ))
        }

        // Selections narrow a run to the rows a paired A/B comparison needs; unset means every row.
        // One case per process gives an absolute footprint that earlier rows do not carry over.
        let fixtureSelection = Self.selection("KROMORA_LIVE_EDIT_REPLAY_FIXTURES")
        let viewSelection = Self.selection("KROMORA_LIVE_EDIT_REPLAY_VIEWS")
        let caseSelection = Self.selection("KROMORA_LIVE_EDIT_REPLAY_CASES")
        var rows: [Row] = []
        var skipped: [String] = []
        var revision: UInt64 = 0
        for (name, source, hasSubject) in sources where fixtureSelection?.contains(name) ?? true {
            for view in View.allCases where viewSelection?.contains(view.rawValue) ?? true {
                for item in Self.cases where caseSelection?.contains(item.label) ?? true {
                    // Vision reports no subject for a subjectless frame, and that failure ends the
                    // whole render. Measure semantic cases only where a subject exists.
                    if item.mask.hasSemantic, !hasSubject {
                        skipped.append("\(name)/\(view.rawValue)/\(item.label)")
                        continue
                    }
                    let engine = await Self.makeEngine()
                    for pass in ["cold", "warm"] {
                        let row = try await Self.measurePass(
                            engine: engine, fixture: name, source: source, view: view, item: item,
                            look: look, pass: pass, revision: &revision
                        )
                        rows.append(row)
                    }
                }
            }
        }

        let telemetry = await Self.telemetryCostMicroseconds()
        var missing: [String] = []
        if fixtureSelection == nil, Fixtures.localRAWURLs.isEmpty {
            missing.append("camera RAW and linear DNG: none in realworldtest/ or KROMORA_RAW_FIXTURE_DIR")
        }
        if !skipped.isEmpty {
            missing.append("semantic cases skipped on subjectless fixtures (\(skipped.count)): "
                + skipped.prefix(4).joined(separator: ", ") + (skipped.count > 4 ? ", …" : ""))
        }
        Self.report(rows: rows, telemetryMicroseconds: telemetry,
                    missing: missing.isEmpty ? "none" : missing.joined(separator: "; "))
        if let output = ProcessInfo.processInfo.environment["KROMORA_LIVE_EDIT_REPLAY_OUTPUT"] {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(rows).write(to: URL(fileURLWithPath: output))
        }
        XCTAssertFalse(rows.isEmpty)
        XCTAssertEqual(rows.reduce(0) { $0 + $1.failures }, 0, "Replay has failed frames; do not publish them as timings")
    }

    /// The engine the app runs: semantic masks resolve through a photo-analysis coordinator bound to
    /// this same engine, as `AppViewModel` installs them. The default resolver cannot resolve a
    /// semantic definition at all, so a plain `RenderEngine()` would fail every semantic case.
    private static func makeEngine() async -> RenderEngine {
        let engine = RenderEngine()
        await engine.installSemanticMaskCoordinator(PhotoAnalysisCoordinator(engine: engine))
        return engine
    }

    // MARK: - One pass

    private static func measurePass(
        engine: RenderEngine,
        fixture: String,
        source: ImageSource,
        view: View,
        item: Case,
        look: CubeLUT,
        pass: String,
        revision: inout UInt64
    ) async throws -> Row {
        let finalRenderer = FinalRenderer()
        let before = await engine.workStatistics()
        let beforeCache = await engine.cacheStatistics()
        let footprintStart = physFootprint()
        var footprintPeak = footprintStart

        var cpu: [Double] = []
        var gpu: [Double] = []
        var final: [Double] = []
        var development: [Double] = []
        var grade: [Double] = []
        var masks: [Double] = []
        var composition: [Double] = []
        var texture: [Double] = []
        var pixels = 0
        var failures = 0
        for value in item.control.ramp {
            revision &+= 1
            var request = RenderRequest(
                source: source,
                // The app always supplies the asset identity; mask provenance is checked against it.
                assetID: PhotoAnalysisCoordinator.assetID(for: source),
                document: document(control: item.control, mask: item.mask, look: item.look,
                                   value: value, lut: look),
                lut: item.look ? look : nil,
                targetSize: Self.targetSize(for: view, source: source),
                sourceROI: roi(for: view, source: source),
                quality: .interactive,
                output: .raster,
                requestRevision: revision
            )
            let started = LiveEditTelemetryClock.now
            if stageTimingEnabled { request.stageTraceID = UUID() }
            let image = await engine.makeCIImage(request)
            let stages: RenderStageTimings?
            if let id = request.stageTraceID {
                stages = await engine.takeStageTiming(id: id)
            } else {
                stages = nil
            }
            cpu.append((LiveEditTelemetryClock.now - started) * 1_000)
            guard let image else {
                failures += 1
                continue
            }
            if stageTimingEnabled {
                guard let stages else { throw ReplayError.missingStageTiming }
                guard let d = stages.development, let g = stages.grade, let m = stages.masks,
                      let c = stages.composition, let t = stages.texture else {
                    throw ReplayError.missingStageTiming
                }
                development.append(d * 1_000)
                grade.append(g * 1_000)
                masks.append(m * 1_000)
                composition.append(c * 1_000)
                texture.append(t * 1_000)
            }
            pixels = Int(image.extent.width * image.extent.height)
            if let timing = finalRenderer.render(image) {
                final.append(timing.wallMS)
                gpu.append(timing.gpuMS)
            } else {
                failures += 1
            }
            footprintPeak = max(footprintPeak, physFootprint())
        }

        let footprintEnd = physFootprint()
        let after = await engine.workStatistics()
        let afterCache = await engine.cacheStatistics()
        let submissions = after.processingPrefixTextureSubmissions
            - before.processingPrefixTextureSubmissions
        let readbacks = after.processingPrefixCPUReadbacks - before.processingPrefixCPUReadbacks
        return Row(
            fixture: fixture,
            view: view.rawValue,
            caseLabel: item.label,
            pass: pass,
            values: item.control.ramp.count,
            failures: failures,
            effectivePixels: pixels,
            cpuMS: Stats(cpu),
            gpuMS: Stats(gpu),
            finalMS: Stats(final),
            developmentMS: Stats(development),
            gradeMS: Stats(grade),
            masksMS: Stats(masks),
            compositionMS: Stats(composition),
            textureMS: Stats(texture),
            prefixSubmissionsPerValue: Double(submissions) / Double(max(1, item.control.ramp.count)),
            prefixCPUReadbacksPerValue: Double(readbacks) / Double(max(1, item.control.ramp.count)),
            materializationBudgetSkips: after.materializationBudgetSkips - before.materializationBudgetSkips,
            prefixCacheHits: afterCache.processingPrefix.hits - beforeCache.processingPrefix.hits,
            prefixCacheMisses: afterCache.processingPrefix.misses - beforeCache.processingPrefix.misses,
            localMaskCacheHits: afterCache.localMask.hits - beforeCache.localMask.hits,
            localMaskCacheMisses: afterCache.localMask.misses - beforeCache.localMask.misses,
            footprintStartMB: megabytes(footprintStart),
            footprintEndMB: megabytes(footprintEnd),
            footprintPeakMB: megabytes(footprintPeak),
            footprintPeakDeltaMB: megabytes(footprintPeak &- footprintStart)
        )
    }

    private enum ReplayError: Error { case missingStageTiming }

    // MARK: - Document and request shapes

    /// Layer and component identities stay fixed across a ramp, as they do in the app: a drag edits a
    /// layer, it does not recreate it. Fresh UUIDs per value would make every identity-keyed cache
    /// miss and would measure a pattern a user cannot produce.
    private static let layerIDs: [UUID] = (0..<5).map { _ in UUID() }
    private static let componentIDs: [UUID] = (0..<5).map { _ in UUID() }

    private static func document(
        control: Control, mask: Mask, look: Bool, value: Double, lut: CubeLUT
    ) -> EditDocument {
        var layers: [LocalAdjustmentLayer] = []
        for index in 0..<mask.gradientLayerCount {
            let isEarlierThanLast = index < mask.gradientLayerCount - 1
            layers.append(LocalAdjustmentLayer(
                id: layerIDs[index],
                components: [MaskComponent(id: componentIDs[index], source: .linear(LinearGradientDefinition()))],
                adjustments: mask == .lastLayerOnly && isEarlierThanLast
                    ? LocalAdjustments()
                    : LocalAdjustments(exposure: 0.5)
            ))
        }
        if mask.hasSemantic {
            layers.append(LocalAdjustmentLayer(
                id: layerIDs[4],
                components: [MaskComponent(id: componentIDs[4], source: .semantic(SemanticMaskDefinition(target: .subject)))],
                adjustments: LocalAdjustments(exposure: 0.5)
            ))
        }
        var document = EditDocument()
        switch control {
        case .exposure: document.light.exposure = value
        case .hue: document.color.mixer.red.hue = value
        case .textureUp, .textureDown: document.effects.texture = value
        case .grain: document.effects.grain.amount = value
        case .decoderExposure: document.rawDevelop.exposure = value
        case .localExposure:
            if !layers.isEmpty { layers[0].adjustments.exposure = value }
        case .localExposureLast:
            if !layers.isEmpty { layers[layers.count - 1].adjustments.exposure = value }
        case .localTexture:
            if !layers.isEmpty { layers[0].adjustments.texture = value }
        case .localTextureLast:
            if !layers.isEmpty { layers[layers.count - 1].adjustments.texture = value }
        case .maskMoveLast:
            if !layers.isEmpty { layers[layers.count - 1].components[0].source = movedGradient(value) }
        case .maskMoveFirst:
            if !layers.isEmpty { layers[0].components[0].source = movedGradient(value) }
        }
        if look { document.lut = LUTSettings(lutID: lut.lutID, intensity: 1) }
        document.localAdjustments = layers
        return document
    }

    /// A gradient whose centre travels down the frame as `value` (0...1) rises, so the mask geometry
    /// changes on every tick of a changing-mask drag.
    private static func movedGradient(_ value: Double) -> MaskSource {
        .linear(LinearGradientDefinition(
            center: CGPoint(x: 0.5, y: 0.25 + 0.5 * value), angle: .pi / 2, falloff: 0.5
        ))
    }

    /// The crop a 100% view shows: the preview box centred on the source, clipped to the source.
    private static func cropRect(for source: ImageSource) -> CGRect {
        let extent = source.nativeExtent
        let width = min(viewport.width, extent.width)
        let height = min(viewport.height, extent.height)
        return CGRect(x: (extent.width - width) / 2, y: (extent.height - height) / 2,
                      width: width, height: height)
    }

    private static func roi(for view: View, source: ImageSource) -> CGRect? {
        switch view {
        case .fit: return nil
        case .zoom100: return cropRect(for: source)
        }
    }

    /// Fit scales the whole frame into the preview box. A 100% view targets the native frame and
    /// asks for a native-scale crop of it, as the coordinator does: `targetSize` is the full frame,
    /// and `sourceROI` selects the visible part. Targeting the crop size instead would scale it.
    private static func targetSize(for view: View, source: ImageSource) -> CGSize {
        switch view {
        case .fit: return viewport
        case .zoom100: return source.nativeExtent
        }
    }

    // MARK: - Fixtures

    private enum GeneratedFormat { case jpeg, heic }

    private static func generatedSource(
        format: GeneratedFormat, in directory: URL
    ) throws -> ImageSource? {
        let width = 4032, height = 3024
        let url: URL?
        switch format {
        case .jpeg:
            url = try Fixtures.writeGradientJPEG(
                width: width, height: height, orientation: 1,
                named: "replay.jpg", in: directory
            )
        case .heic:
            url = try Fixtures.writeGradientHEIC(
                width: width, height: height, orientation: 1,
                named: "replay.heic", in: directory
            )
        }
        guard let url, let size = Fixtures.storedSize(of: url) else { return nil }
        return ImageSource(url: url, nativeExtent: size)
    }

    /// A committed photo-intelligence portrait with a detectable subject. It is the one fixture
    /// whose semantic masks resolve to real Vision regions rather than a provider failure.
    private static func committedPortrait() -> ImageSource? {
        guard let url = Bundle.module.url(
            forResource: "ai-clear-backlit-portrait", withExtension: "jpg",
            subdirectory: "Resources/PhotoIntelligence"
        ), let size = Fixtures.storedSize(of: url) else { return nil }
        return ImageSource(url: url, nativeExtent: size)
    }

    /// An identity Look at `KROMORA_LIVE_EDIT_REPLAY_LOOK_SIZE` samples per axis (default 33, the
    /// shipped starter size). 65 is the largest cube the app accepts (`CubeLUT.maximumSupportedSize`),
    /// so it is the heaviest single Look a user can apply. The pixels are unchanged at any size.
    private static func makeLook(in directory: URL) throws -> CubeLUT {
        let size = Int(ProcessInfo.processInfo.environment["KROMORA_LIVE_EDIT_REPLAY_LOOK_SIZE"] ?? "") ?? 33
        let url = try Fixtures.writeCube(
            Fixtures.identityCubeText(size: size), named: "replay-look-\(size).cube", in: directory
        )
        return try CubeLUT(url: url)
    }

    // MARK: - Measurement support

    /// Final presentation cost: the rendered image written to a Metal texture on the GPU, with the
    /// command buffer's own GPU interval alongside the wall time of the whole round trip.
    private final class FinalRenderer {
        private let device: MTLDevice?
        private let queue: MTLCommandQueue?
        private let context: CIContext?
        private var textures: [String: MTLTexture] = [:]

        init() {
            device = MTLCreateSystemDefaultDevice()
            queue = device?.makeCommandQueue()
            context = device.map { CIContext(mtlDevice: $0) }
        }

        func render(_ image: CIImage) -> (wallMS: Double, gpuMS: Double)? {
            guard let device, let queue, let context else { return nil }
            let width = Int(image.extent.width.rounded(.up))
            let height = Int(image.extent.height.rounded(.up))
            guard width > 0, height > 0 else { return nil }
            let key = "\(width)x\(height)"
            let texture: MTLTexture
            if let cached = textures[key] {
                texture = cached
            } else {
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(
                    pixelFormat: .rgba16Float, width: width, height: height, mipmapped: false
                )
                descriptor.usage = [.renderTarget, .shaderWrite]
                guard let made = device.makeTexture(descriptor: descriptor) else { return nil }
                textures[key] = made
                texture = made
            }
            guard let buffer = queue.makeCommandBuffer() else { return nil }
            let started = LiveEditTelemetryClock.now
            context.render(
                image, to: texture, commandBuffer: buffer, bounds: image.extent,
                colorSpace: CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
            )
            buffer.commit()
            buffer.waitUntilCompleted()
            let wall = (LiveEditTelemetryClock.now - started) * 1_000
            let gpu = (buffer.gpuEndTime - buffer.gpuStartTime) * 1_000
            return (wall, gpu)
        }
    }

    private static func physFootprint() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? UInt64(info.phys_footprint) : 0
    }

    private static func megabytes(_ bytes: UInt64) -> Double {
        Double(bytes) / 1_048_576
    }

    /// Comma-separated names from an environment variable, or nil when it is unset so every row runs.
    private static func selection(_ variable: String) -> Set<String>? {
        guard let raw = ProcessInfo.processInfo.environment[variable], !raw.isEmpty else { return nil }
        return Set(raw.split(separator: ",").map(String.init))
    }

    /// Cost of the instrumentation a single live value records on the main actor: admission, two
    /// stage marks, and one presentation. Measured on its own so the render numbers stay unchanged
    /// by the instrumentation being on or off.
    @MainActor
    private static func telemetryCostMicroseconds() -> Double {
        let telemetry = LiveEditTelemetry()
        let source = ImageSource(url: URL(fileURLWithPath: "/tmp/replay-telemetry.png"),
                                 nativeExtent: CGSize(width: 4032, height: 3024))
        let request = RenderRequest(source: source, document: EditDocument(), quality: .interactive,
                                    output: .raster)
        // No reset inside the loop: the retained window fills to its bound, so the figure includes
        // the trimming a long session pays for once it has reached steady state.
        let iterations = 20_000
        let started = LiveEditTelemetryClock.now
        for index in 0..<iterations {
            let revision = UInt64(index + 1)
            let time = LiveEditTelemetryClock.now
            telemetry.input(source: source, request: request, revision: revision,
                            time: time, action: LiveEditAction(time: time, value: Double(index)))
            telemetry.mark(revision, renderStart: time, renderEnd: time)
            telemetry.markPresented(revision, at: time, semanticCoveragePending: false)
        }
        return (LiveEditTelemetryClock.now - started) * 1_000_000 / Double(iterations)
    }

    private static func report(rows: [Row], telemetryMicroseconds: Double, missing: String) {
        #if DEBUG
        let configuration = "debug (not a baseline)"
        #else
        let configuration = "release"
        #endif
        print("LIVE_EDIT_REPLAY configuration=\(configuration) host=\(ProcessInfo.processInfo.operatingSystemVersionString)")
        print("LIVE_EDIT_REPLAY stage_timing=\(stageTimingEnabled ? "on" : "off")")
        print("LIVE_EDIT_REPLAY telemetry_per_value_us=\(String(format: "%.2f", telemetryMicroseconds))")
        print("LIVE_EDIT_REPLAY missing=\(missing)")
        func ms(_ value: Double?) -> String { value.map { String(format: "%.1f", $0) } ?? "–" }
        for row in rows {
            print("LIVE_EDIT_REPLAY | \(row.fixture) | \(row.view) | \(row.caseLabel) | \(row.pass) "
                + "| px=\(row.effectivePixels) | cpu p50/p95 \(ms(row.cpuMS.p50))/\(ms(row.cpuMS.p95)) "
                + "| gpu p50/p95 \(ms(row.gpuMS.p50))/\(ms(row.gpuMS.p95)) "
                + "| final p50/p95 \(ms(row.finalMS.p50))/\(ms(row.finalMS.p95)) "
                + "| develop p50/p95 \(ms(row.developmentMS.p50))/\(ms(row.developmentMS.p95)) "
                + "| grade p50/p95 \(ms(row.gradeMS.p50))/\(ms(row.gradeMS.p95)) "
                + "| masks p50/p95 \(ms(row.masksMS.p50))/\(ms(row.masksMS.p95)) "
                + "| composition p50/p95 \(ms(row.compositionMS.p50))/\(ms(row.compositionMS.p95)) "
                + "| texture p50/p95 \(ms(row.textureMS.p50))/\(ms(row.textureMS.p95)) "
                + "| submissions/value \(String(format: "%.2f", row.prefixSubmissionsPerValue)) "
                + "| cpu readbacks/value \(String(format: "%.2f", row.prefixCPUReadbacksPerValue)) "
                + "| prefix hit/miss \(row.prefixCacheHits)/\(row.prefixCacheMisses) "
                + "| mask hit/miss \(row.localMaskCacheHits)/\(row.localMaskCacheMisses) "
                + "| footprint start/end/peak \(String(format: "%.1f", row.footprintStartMB))/"
                + "\(String(format: "%.1f", row.footprintEndMB))/\(String(format: "%.1f", row.footprintPeakMB)) MB "
                + "(peak +\(String(format: "%.1f", row.footprintPeakDeltaMB)) MB) "
                + "| failures \(row.failures)")
        }
    }
}
