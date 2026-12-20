import CoreGraphics
import CoreImage
import Foundation
import Metal
import XCTest
@testable import KromoraKit

/// Acceptance coverage for LUMO-304's completed processing-prefix boundary.
///
/// These tests intentionally use the real RenderEngine. The normal initializer exercises the
/// private Metal texture path, while the injected-context initializer is the deterministic
/// non-GPU seam for the CPU fallback.
@MainActor
final class RenderEngineProcessingPrefixAcceptanceTests: TempDirectoryTestCase {

    func testNoZeroFillStaticTest() throws {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/KromoraKit/Models/RenderEngine.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        let hotPath = try XCTUnwrap(
            source.range(of: "    private func materializedImage(")
                .flatMap { start in
                    source[start.upperBound...].range(of: "    private func materializationEstimate(")
                        .map { end in String(source[start.lowerBound..<end.lowerBound]) }
                },
            "could not isolate the materializedImage hot path"
        )

        XCTAssertFalse(hotPath.contains("Data(repeating: 0"))
        XCTAssertFalse(hotPath.contains("Data(count:"))
        XCTAssertTrue(hotPath.contains("UnsafeMutableRawPointer.allocate"))
        XCTAssertTrue(hotPath.contains("Data("))
        XCTAssertTrue(hotPath.contains("bytesNoCopy:"))
    }

    func testNoCPUUploadOnDownstreamTickTest() async throws {
        try XCTSkipUnless(
            MTLCreateSystemDefaultDevice() != nil,
            "Metal is unavailable on this host"
        )

        let source = try makeSource()
        let engine = RenderEngine()
        let prefix = EditDocument(
            light: LightAdjustments(exposure: 0.25),
            effects: EffectsAdjustments(texture: 20, grain: GrainAdjustments(amount: 10))
        )
        let changed = EditDocument(
            light: prefix.light,
            effects: EffectsAdjustments(texture: 20, grain: GrainAdjustments(amount: 70))
        )

        let look = TestImages.warmLUT(name: "base-look")
        _ = await engine.makeCGImage(request(source: source, document: prefix, lut: look))
        let beforeTick = await engine.workStatistics()
        XCTAssertEqual(beforeTick.processingPrefixCPUReadbacks, 0)
        XCTAssertEqual(beforeTick.processingPrefixTextureSubmissions, 1)

        _ = await engine.makeCGImage(request(source: source, document: changed, lut: look))
        let afterTick = await engine.workStatistics()
        XCTAssertEqual(
            afterTick.processingPrefixCPUReadbacks - beforeTick.processingPrefixCPUReadbacks,
            0,
            "a grain-only tick must not allocate a CPU bitmap for the warm prefix"
        )
        XCTAssertEqual(
            afterTick.processingPrefixTextureSubmissions
                - beforeTick.processingPrefixTextureSubmissions,
            0,
            "a grain-only tick must not re-submit the cached prefix texture"
        )

        let cache = await engine.cacheStatistics()
        XCTAssertEqual(cache.processingPrefix.hits, 1)
        XCTAssertEqual(cache.processingPrefix.count, 1)
    }

    func testPrefixPixelParityTest() async throws {
        try XCTSkipUnless(
            MTLCreateSystemDefaultDevice() != nil,
            "Metal is unavailable on this host"
        )

        let source = try makeSource()
        let document = EditDocument(
            light: LightAdjustments(exposure: 0.35, contrast: 12),
            color: ColorAdjustments(saturation: 0.18),
            effects: EffectsAdjustments(texture: 18, clarity: 12,
                                        grain: GrainAdjustments(amount: 25)),
            lut: LUTSettings(lutID: TestImages.warmLUT().lutID, intensity: 0.65)
        )
        let lut = TestImages.warmLUT()
        let request = request(source: source, document: document, lut: lut)

        let textureEngine = RenderEngine()
        let cpuEngine = RenderEngine(context: CIContext(options: [.workingColorSpace: WorkingSpace.current.linearWorkingColorSpace]))
        let textureImageResult = await textureEngine.makeCGImage(request)
        let cpuImageResult = await cpuEngine.makeCGImage(request)
        let textureImage = try XCTUnwrap(textureImageResult)
        let cpuImage = try XCTUnwrap(cpuImageResult)

        assertPixelsEqual(
            try Pixels.bytes(of: textureImage), try Pixels.bytes(of: cpuImage), tolerance: 1,
            "texture-backed and CPU-materialized prefixes must preserve final pixels"
        )

        let textureWork = await textureEngine.workStatistics()
        let cpuWork = await cpuEngine.workStatistics()
        XCTAssertEqual(textureWork.processingPrefixTextureSubmissions, 1)
        XCTAssertEqual(textureWork.processingPrefixCPUReadbacks, 0)
        XCTAssertEqual(cpuWork.processingPrefixTextureSubmissions, 0)
        XCTAssertEqual(cpuWork.processingPrefixCPUReadbacks, 1)
    }

    func testNonGPUFallbackTest() async throws {
        let source = try makeSource()
        let document = EditDocument(
            light: LightAdjustments(exposure: 0.2),
            effects: EffectsAdjustments(texture: 16, clarity: 8)
        )
        let request = request(source: source, document: document)
        let fallbackEngine = RenderEngine(context: CIContext(options: [.workingColorSpace: WorkingSpace.current.linearWorkingColorSpace]))
        let referenceEngine = RenderEngine()

        let fallbackImageResult = await fallbackEngine.makeCGImage(request)
        let referenceImageResult = await referenceEngine.makeCGImage(request)
        let fallbackImage = try XCTUnwrap(fallbackImageResult)
        let referenceImage = try XCTUnwrap(referenceImageResult)
        assertPixelsEqual(
            try Pixels.bytes(of: fallbackImage), try Pixels.bytes(of: referenceImage), tolerance: 1,
            "the non-GPU prefix fallback must produce the same pixels"
        )

        let work = await fallbackEngine.workStatistics()
        XCTAssertEqual(work.processingPrefixCPUReadbacks, 1,
                       "the forced non-GPU context must exercise materializedImage")
        XCTAssertEqual(work.processingPrefixTextureSubmissions, 0)
        let cache = await fallbackEngine.cacheStatistics()
        XCTAssertEqual(cache.processingPrefix.count, 1)
        XCTAssertGreaterThan(cache.processingPrefix.costBytes, 0)
    }

    func testOutputIdenticalTest() async throws {
        let source = try makeSource()
        let documents = [
            EditDocument(
                light: LightAdjustments(exposure: 0.2, contrast: 8),
                effects: EffectsAdjustments(texture: 16, clarity: 8)
            ),
            EditDocument(
                light: LightAdjustments(exposure: -0.35, highlights: -12, shadows: 18),
                color: ColorAdjustments(saturation: 0.14),
                effects: EffectsAdjustments(texture: 12, grain: GrainAdjustments(amount: 20))
            ),
        ]

        for document in documents {
            let firstResult = await RenderEngine(context: CIContext(options: [.workingColorSpace: WorkingSpace.current.linearWorkingColorSpace])).makeCGImage(
                request(source: source, document: document)
            )
            let secondResult = await RenderEngine(context: CIContext(options: [.workingColorSpace: WorkingSpace.current.linearWorkingColorSpace])).makeCGImage(
                request(source: source, document: document)
            )
            let first = try XCTUnwrap(firstResult)
            let second = try XCTUnwrap(secondResult)
            let firstHash = RenderCacheHash.digest(Data(try Pixels.bytes(of: first)))
            let secondHash = RenderCacheHash.digest(Data(try Pixels.bytes(of: second)))
            XCTAssertEqual(firstHash, secondHash, "fresh CPU prefix materializations must match")
        }
    }

    func testPressureEvictsTexturePrefixTest() async throws {
        try XCTSkipUnless(
            MTLCreateSystemDefaultDevice() != nil,
            "Metal is unavailable on this host"
        )

        let source = try makeSource()
        let engine = RenderEngine()
        let document = EditDocument(
            light: LightAdjustments(exposure: 0.25),
            effects: EffectsAdjustments(texture: 20)
        )
        _ = await engine.makeCGImage(request(source: source, document: document))

        let warm = await engine.cacheStatistics()
        XCTAssertEqual(warm.processingPrefix.count, 1)
        XCTAssertGreaterThan(warm.processingPrefix.costBytes, 0)

        await engine.evictForMemoryPressure()
        let evicted = await engine.cacheStatistics()
        XCTAssertEqual(evicted.processingPrefix.count, 0)
        XCTAssertEqual(evicted.processingPrefix.costBytes, 0)
        XCTAssertGreaterThanOrEqual(evicted.processingPrefix.evictions, 1)
    }

    func testSettledPublishCountTest() async throws {
        let source = try makeSource()
        let engine = RenderEngine()
        let coordinator = PreviewCoordinator(engine: engine, settleDelay: .zero)
        var publicationLog: [String] = []
        var publishedFrame = false
        var publishedPhase: PreviewCoordinator.Phase?
        coordinator.onPublication = { publication in
            let frame = publication.gpuImage == nil ? "cpu" : "gpu"
            publicationLog.append("settled:\(frame)")
            publishedFrame = publication.gpuImage != nil || publication.image != nil
            publishedPhase = publication.phase
        }

        let document = EditDocument(
            light: LightAdjustments(exposure: 0.25),
            effects: EffectsAdjustments(texture: 20, grain: GrainAdjustments(amount: 40))
        )

        let completionGate = PrefixCompletionGate()
        await engine.setProcessingPrefixCompletionHook {
            await completionGate.pause()
        }
        coordinator.submit(request(source: source, document: document), phase: .settled)

        let gateDeadline = Date().addingTimeInterval(5)
        while !(await completionGate.entered) {
            if Date() > gateDeadline {
                return XCTFail("timed out waiting for the prefix completion re-entry window")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        await engine.invalidateRenderCaches()
        await completionGate.release()

        try await waitUntil("the settled publication") {
            publicationLog.count == 1
        }
        try await Task.sleep(for: .milliseconds(25))

        XCTAssertEqual(publicationLog.count, 1,
                       "one settle must produce one publication, with no blank intermediate")
        XCTAssertEqual(publishedPhase, .settled)
        XCTAssertTrue(publishedFrame, "the settled publication must carry a non-nil frame")
        let cache = await engine.cacheStatistics()
        XCTAssertEqual(cache.processingPrefix.count, 0,
                       "an invalidated in-flight prefix must not be inserted after completion")
    }

    func testPrefixKeyDistinguishesLookIdentityAndIntensity() async throws {
        let source = try makeSource()
        let engine = RenderEngine()
        let sliders = EditDocument(light: LightAdjustments(exposure: 0.25))
        let warm = TestImages.warmLUT(name: "key-warm")
        let identity = TestImages.identityLUT(name: "key-identity")
        func document(_ look: CubeLUT?, _ intensity: Double) -> EditDocument {
            var document = sliders
            if let look { document.lut = LUTSettings(lutID: look.lutID, intensity: intensity) }
            return document
        }

        _ = await engine.makeCGImage(request(source: source, document: document(warm, 1), lut: warm))
        _ = await engine.makeCGImage(request(source: source, document: document(warm, 0.5), lut: warm))
        _ = await engine.makeCGImage(request(source: source, document: document(identity, 1), lut: identity))
        _ = await engine.makeCGImage(request(source: source, document: document(nil, 1)))

        let cache = await engine.cacheStatistics()
        XCTAssertEqual(cache.processingPrefix.hits, 0,
                       "documents differing only by Look or intensity must never share a prefix")
        XCTAssertEqual(cache.processingPrefix.misses, 4)
        XCTAssertEqual(cache.processingPrefix.count, 4)
    }

    func testSliderAndIntensityChangesReuseTheDevelopedSource() async throws {
        let source = try makeSource()
        let engine = RenderEngine()
        let look = TestImages.warmLUT(name: "reuse-warm")
        func document(exposure: Double, intensity: Double) -> EditDocument {
            EditDocument(
                light: LightAdjustments(exposure: exposure),
                lut: LUTSettings(lutID: look.lutID, intensity: intensity)
            )
        }

        _ = await engine.makeCGImage(request(source: source, document: document(exposure: 0.2, intensity: 1), lut: look))
        _ = await engine.makeCGImage(request(source: source, document: document(exposure: 0.6, intensity: 1), lut: look))
        _ = await engine.makeCGImage(request(source: source, document: document(exposure: 0.6, intensity: 0.4), lut: look))

        let cache = await engine.cacheStatistics()
        XCTAssertEqual(cache.developedSource.misses, 1, "only the first render may decode the source")
        XCTAssertEqual(cache.developedSource.hits, 2)
        XCTAssertEqual(cache.processingPrefix.misses, 3, "each change re-runs the graph from the Look onward")
    }

    /// KRMA-1263: the value a slider is moving through is read once, by the final texture. Its
    /// prefix is therefore composed lazily instead of completed, and the next tick never reads it.
    func testMovedInteractiveGradeIsComposedLazilyAndMatchesCompleted() async throws {
        try XCTSkipUnless(
            MTLCreateSystemDefaultDevice() != nil,
            "Metal is unavailable on this host"
        )

        let source = try makeSource()
        let engine = RenderEngine()
        func document(_ exposure: Double) -> EditDocument {
            EditDocument(light: LightAdjustments(exposure: exposure, contrast: 10))
        }

        // The first interactive value has no predecessor, so it is completed and cached as before.
        _ = await engine.makeCGImage(request(source: source, document: document(0.2), quality: .interactive))
        let beforeMove = await engine.workStatistics()
        let movedResult = await engine.makeCGImage(request(source: source, document: document(0.6), quality: .interactive))
        let moved = try XCTUnwrap(movedResult)
        let afterMove = await engine.workStatistics()

        XCTAssertEqual(
            afterMove.processingPrefixTextureSubmissions - beforeMove.processingPrefixTextureSubmissions, 0,
            "a moved interactive grade must not complete a one-use prefix texture"
        )
        XCTAssertEqual(afterMove.processingPrefixMaterializations, beforeMove.processingPrefixMaterializations)
        let cache = await engine.cacheStatistics()
        XCTAssertEqual(cache.processingPrefix.count, 1, "the moved value must not be retained for reuse")

        // A fresh engine's first interactive request completes the same value, so it is the reference.
        let referenceEngine = RenderEngine()
        let referenceResult = await referenceEngine.makeCGImage(request(source: source, document: document(0.6), quality: .interactive))
        let reference = try XCTUnwrap(referenceResult)
        let referenceWork = await referenceEngine.workStatistics()
        XCTAssertEqual(referenceWork.processingPrefixTextureSubmissions, 1)
        assertPixelsEqual(
            try Pixels.bytes(of: moved), try Pixels.bytes(of: reference), tolerance: 1,
            "lazy and completed grades must agree to one 8-bit step at interactive precision"
        )
    }

    func testMovedInteractiveGradeWithVisibleLocalLayerIsStillCompleted() async throws {
        try XCTSkipUnless(
            MTLCreateSystemDefaultDevice() != nil,
            "Metal is unavailable on this host"
        )

        // A visible local layer reads the grade on both branches of its blend, so the grade stays a
        // completed boundary to avoid evaluating that graph twice.
        let source = try makeSource()
        let engine = RenderEngine()
        var localAdjustments = LocalAdjustments.neutral
        localAdjustments.exposure = 0.5
        func document(_ exposure: Double) -> EditDocument {
            EditDocument(
                light: LightAdjustments(exposure: exposure),
                localAdjustments: [LocalAdjustmentLayer(
                    name: "branch",
                    components: [MaskComponent(source: .radial(RadialGradientDefinition()))],
                    adjustments: localAdjustments
                )]
            )
        }

        _ = await engine.makeCGImage(request(source: source, document: document(0.2), quality: .interactive))
        let before = await engine.workStatistics()
        _ = await engine.makeCGImage(request(source: source, document: document(0.6), quality: .interactive))
        let after = await engine.workStatistics()

        XCTAssertEqual(after.processingPrefixTextureSubmissions - before.processingPrefixTextureSubmissions, 1)
    }

    func testStableInteractiveGradeStillHitsTheCache() async throws {
        let source = try makeSource()
        let engine = RenderEngine()
        let document = EditDocument(light: LightAdjustments(exposure: 0.4))

        _ = await engine.makeCGImage(request(source: source, document: document, quality: .interactive))
        let before = await engine.workStatistics()
        _ = await engine.makeCGImage(request(source: source, document: document, quality: .interactive))
        let after = await engine.workStatistics()

        let cache = await engine.cacheStatistics()
        XCTAssertEqual(cache.processingPrefix.hits, 1, "a repeated interactive key must reuse the completed prefix")
        XCTAssertEqual(after.processingPrefixTextureSubmissions - before.processingPrefixTextureSubmissions, 0)
    }

    /// Movement is a property of one control on one photo. Requests for another photo between two
    /// ticks of a drag must not hide the move, or the drag's next value is completed as if stable.
    func testMovedInteractiveGradeIsDetectedAcrossAlternatingSources() async throws {
        try XCTSkipUnless(
            MTLCreateSystemDefaultDevice() != nil,
            "Metal is unavailable on this host"
        )

        let dragged = try makeSource(named: "dragged.png")
        let other = try makeSource(named: "other.png", width: 80, height: 60)
        let engine = RenderEngine()
        func document(_ exposure: Double) -> EditDocument {
            EditDocument(light: LightAdjustments(exposure: exposure, contrast: 10))
        }
        func interactive(_ source: ImageSource, _ exposure: Double) -> RenderRequest {
            request(source: source, document: document(exposure), quality: .interactive)
        }

        _ = await engine.makeCGImage(interactive(dragged, 0.2))
        _ = await engine.makeCGImage(interactive(other, 0.2))

        let before = await engine.workStatistics()
        _ = await engine.makeCGImage(interactive(dragged, 0.6))
        let afterMove = await engine.workStatistics()
        XCTAssertEqual(
            afterMove.processingPrefixTextureSubmissions - before.processingPrefixTextureSubmissions, 0,
            "the dragged photo's moved value must stay lazy although another photo was requested in between"
        )

        _ = await engine.makeCGImage(interactive(other, 0.6))
        let afterOther = await engine.workStatistics()
        XCTAssertEqual(
            afterOther.processingPrefixTextureSubmissions - afterMove.processingPrefixTextureSubmissions, 0,
            "the other photo's own move is detected from its own last key"
        )
    }

    /// A request that joins an in-flight prefix must not change how a later request is judged. The
    /// two runs differ only by the joining request, so the final request must submit the same work.
    func testOverlappingSameKeyRequestDoesNotChangeLaterMovementDecisions() async throws {
        try XCTSkipUnless(
            MTLCreateSystemDefaultDevice() != nil,
            "Metal is unavailable on this host"
        )

        let withoutJoin = try await submissionsForRepeatedValueAfterOverlap(joiningInFlightKey: false)
        let withJoin = try await submissionsForRepeatedValueAfterOverlap(joiningInFlightKey: true)
        XCTAssertEqual(withJoin, withoutJoin,
                       "a request that joins an in-flight prefix must leave movement state untouched")
    }

    /// Runs: a stable 0.2 flight paused mid-completion, a moved 0.6 request, an optional request
    /// for 0.2 that overlaps the paused flight, then a repeated 0.6. Returns the texture submissions
    /// of that final request.
    private func submissionsForRepeatedValueAfterOverlap(joiningInFlightKey: Bool) async throws -> Int {
        let source = try makeSource()
        let engine = RenderEngine()
        func interactive(_ exposure: Double) -> RenderRequest {
            request(source: source, document: EditDocument(
                light: LightAdjustments(exposure: exposure, contrast: 10)
            ), quality: .interactive)
        }

        let gate = PrefixCompletionGate()
        await engine.setProcessingPrefixCompletionHook { await gate.pause() }
        let firstTick = Task { await engine.makeCGImage(interactive(0.2)) }
        try await waitUntil("the first prefix to reach its completion gate") {
            await gate.entered
        }

        _ = await engine.makeCGImage(interactive(0.6))
        let overlap = joiningInFlightKey ? Task { await engine.makeCGImage(interactive(0.2)) } : nil
        await gate.release()
        _ = await firstTick.value
        _ = await overlap?.value

        let before = await engine.workStatistics()
        _ = await engine.makeCGImage(interactive(0.6))
        let after = await engine.workStatistics()
        return after.processingPrefixTextureSubmissions - before.processingPrefixTextureSubmissions
    }

    func testSettledRenderAfterMovedInteractiveTicksMatchesAFreshPreview() async throws {
        try XCTSkipUnless(
            MTLCreateSystemDefaultDevice() != nil,
            "Metal is unavailable on this host"
        )

        let source = try makeSource()
        let engine = RenderEngine()
        func document(_ exposure: Double) -> EditDocument {
            EditDocument(light: LightAdjustments(exposure: exposure, contrast: 10))
        }
        for exposure in [0.2, 0.4, 0.6, 0.8] {
            _ = await engine.makeCGImage(request(source: source, document: document(exposure), quality: .interactive))
        }

        // Settled renders are never lazy: the final value is completed, cached and must match a fresh
        // settled render exactly.
        let before = await engine.workStatistics()
        let settledResult = await engine.makeCGImage(request(source: source, document: document(0.8)))
        let settled = try XCTUnwrap(settledResult)
        let after = await engine.workStatistics()
        let freshResult = await RenderEngine().makeCGImage(request(source: source, document: document(0.8)))
        let fresh = try XCTUnwrap(freshResult)

        XCTAssertEqual(after.processingPrefixTextureSubmissions - before.processingPrefixTextureSubmissions, 1,
                       "a settled render must complete its prefix as before")
        assertPixelsEqual(
            try Pixels.bytes(of: settled), try Pixels.bytes(of: fresh), tolerance: 1,
            "settled output must not depend on the interactive ticks that preceded it"
        )
    }

    /// Source identity is the file's content hash, so a second photo needs different pixels.
    private func makeSource(
        named name: String = "prefix-acceptance.png", width: Int = 96, height: Int = 64
    ) throws -> ImageSource {
        let url = try Fixtures.writeGradientPNG(
            width: width, height: height, named: name, in: tempDirectory
        )
        return ImageSource(url: url, nativeExtent: CGSize(width: width, height: height))
    }

    private func request(
        source: ImageSource,
        document: EditDocument,
        lut: CubeLUT? = nil,
        quality: RenderQuality = .preview
    ) -> RenderRequest {
        RenderRequest(
            source: source, document: document, lut: lut,
            targetSize: CGSize(width: 64, height: 64), quality: quality,
            output: .raster, space: .sRGB
        )
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 5,
        _ condition: @escaping @MainActor () async -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !(await condition()) {
            if Date() > deadline { return XCTFail("timed out waiting for \(description)") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

}

private actor PrefixCompletionGate {
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private(set) var entered = false
    private var isReleased = false

    func pause() async {
        entered = true
        guard !isReleased else { return }
        await withCheckedContinuation { continuation in
            releaseContinuation = continuation
        }
    }

    func release() {
        isReleased = true
        releaseContinuation?.resume()
        releaseContinuation = nil
    }
}
