import CoreGraphics
import Foundation
import XCTest

@testable import KromoraKit

final class PhotoAnalysisCoordinatorTests: XCTestCase {
    func testConcurrentDirectMaskRequestsShareOneProviderTask() async throws {
        let provider = CountingMaskProvider(gated: true)
        let coordinator = PhotoAnalysisCoordinator(
            maskProvider: provider,
            stages: [:]
        )
        let source = makeSource()
        let assetID = PhotoAssetID.data(Data([1, 2, 3]))

        let masks = try await withThrowingTaskGroup(of: RegionMask.self, returning: [RegionMask].self) {
            group in
            for _ in 0..<8 {
                group.addTask {
                    try await coordinator.mask(
                        assetID: assetID, source: source, kind: .subject, quality: .preview
                    )
                }
            }
            var values: [RegionMask] = []
            for try await mask in group { values.append(mask) }
            return values
        }

        XCTAssertEqual(masks.count, 8)
        let callCount = await provider.callCount
        let requested = await provider.requested
        XCTAssertEqual(callCount, 1)
        XCTAssertEqual(requested, [PhotoAnalysisStage(kind: .subject, quality: .preview)])
    }

    func testFirstRequestSchedulesBackgroundCacheMaintenance() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KromoraAnalysisMaintenance-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let masks = directory.appendingPathComponent("masks")
        try FileManager.default.createDirectory(at: masks, withIntermediateDirectories: true)
        let legacy = masks.appendingPathComponent("mask-legacy.bin")
        try Data(repeating: 0, count: 16).write(to: legacy)
        let coordinator = PhotoAnalysisCoordinator(
            maskStore: MaskStore(directory: masks),
            cache: PhotoAnalysisCache(directory: directory.appendingPathComponent("cache")),
            maskProvider: CountingMaskProvider(gated: false),
            stages: [:]
        )

        _ = try await coordinator.mask(
            assetID: PhotoAssetID.data(Data([9, 9])), source: makeSource(),
            kind: .subject, quality: .preview
        )
        await coordinator.waitForCacheMaintenance()
        await coordinator.shutdown()

        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))
    }

    func testConcurrentAnalysesShareOneInFlightAnalysisAndItsMaskStage() async throws {
        let provider = CountingMaskProvider(gated: true)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KromoraAnalysisDedup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = PhotoAnalysisCoordinator(
            engine: FakeRenderEngine(),
            maskStore: MaskStore(directory: directory.appendingPathComponent("masks")),
            cache: PhotoAnalysisCache(directory: directory.appendingPathComponent("cache")),
            maskProvider: provider,
            stages: [.fast: [PhotoAnalysisStage(kind: .subject, quality: .analysis)]]
        )
        let source = makeSource()
        let assetID = PhotoAssetID.data(Data([4, 5, 6]))

        let analyses = try await withThrowingTaskGroup(
            of: PhotoAnalysis.self, returning: [PhotoAnalysis].self
        ) { group in
            for _ in 0..<8 {
                group.addTask {
                    try await coordinator.analyze(assetID: assetID, source: source, level: .fast)
                }
            }
            var values: [PhotoAnalysis] = []
            for try await analysis in group { values.append(analysis) }
            return values
        }

        XCTAssertEqual(analyses.count, 8)
        let callCount = await provider.callCount
        XCTAssertEqual(callCount, 1)
    }

    func testCancellingTheOnlyWaiterCancelsUnderlyingMaskWork() async throws {
        let provider = CountingMaskProvider(gated: true)
        let coordinator = PhotoAnalysisCoordinator(maskProvider: provider, stages: [:])
        let source = makeSource()
        let assetID = PhotoAssetID.data(Data([7, 8, 9]))

        let request = Task {
            try await coordinator.mask(
                assetID: assetID, source: source, kind: .subject, quality: .analysis
            )
        }
        try await provider.waitUntilStarted()
        request.cancel()

        do {
            _ = try await request.value
            XCTFail("a cancelled mask request should not return a result")
        } catch is CancellationError {
            // Expected.
        }
        let wasCancelled = await provider.wasCancelled
        XCTAssertTrue(wasCancelled)
    }

    func testCancellingOneOfSeveralWaitersDoesNotCancelTheOthers() async throws {
        let provider = CountingMaskProvider(gated: true)
        let coordinator = PhotoAnalysisCoordinator(maskProvider: provider, stages: [:])
        let source = makeSource()
        let assetID = PhotoAssetID.data(Data([11, 12, 13]))

        let cancelled = Task {
            try await coordinator.mask(
                assetID: assetID, source: source, kind: .subject, quality: .preview
            )
        }
        let survivor = Task {
            try await coordinator.mask(
                assetID: assetID, source: source, kind: .subject, quality: .preview
            )
        }
        try await provider.waitUntilStarted()
        cancelled.cancel()

        let result = try await survivor.value
        XCTAssertEqual(result.kind, .subject)
        let wasCancelled = await provider.wasCancelled
        XCTAssertFalse(wasCancelled)
    }

    func testDirectMaskRequestDoesNotRunGlobalAnalysis() async throws {
        let engine = FakeRenderEngine()
        let provider = CountingMaskProvider(gated: false)
        let coordinator = PhotoAnalysisCoordinator(
            engine: engine,
            maskProvider: provider,
            stages: [:]
        )

        _ = try await coordinator.mask(
            assetID: PhotoAssetID.data(Data([10])),
            source: makeSource(),
            kind: .subject,
            quality: .render
        )

        let histogramCount = await engine.histogramRequests.count
        let callCount = await provider.callCount
        XCTAssertEqual(histogramCount, 0)
        XCTAssertEqual(callCount, 1)
    }

    func testAnalysisCacheHitSkipsMaskProviderOnTheNextRequest() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KromoraAnalysisCache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let cache = PhotoAnalysisCache(directory: directory)
        let provider = CountingMaskProvider(gated: false)
        let coordinator = PhotoAnalysisCoordinator(
            engine: FakeRenderEngine(), cache: cache, maskProvider: provider,
            stages: [.fast: [PhotoAnalysisStage(kind: .subject, quality: .analysis)]]
        )
        let source = makeSource()
        let assetID = PhotoAssetID.data(Data([14, 15, 16]))

        _ = try await coordinator.analyze(assetID: assetID, source: source, level: .fast)
        _ = try await coordinator.analyze(assetID: assetID, source: source, level: .fast)

        let callCount = await provider.callCount
        XCTAssertEqual(callCount, 1)
    }

    func testAnalysisRecordsMeasuredStageTimings() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KromoraAnalysisTimings-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = PhotoAnalysisCoordinator(
            engine: FakeRenderEngine(),
            maskStore: MaskStore(directory: directory.appendingPathComponent("masks")),
            cache: PhotoAnalysisCache(directory: directory.appendingPathComponent("cache")),
            maskProvider: CountingMaskProvider(gated: false),
            stages: [.fast: [PhotoAnalysisStage(kind: .subject, quality: .analysis)]]
        )

        let analysis = try await coordinator.analyze(
            assetID: .data(Data([17, 18, 19])), source: makeSource(), level: .fast
        )

        XCTAssertGreaterThan(analysis.timings.imagePreparation, .zero)
        XCTAssertGreaterThan(analysis.timings.globalTone, .zero)
        XCTAssertGreaterThan(analysis.timings.saliency, .zero)
        XCTAssertGreaterThan(analysis.timings.total, analysis.timings.globalTone)
    }

    func testPendingAnalysisCannotRecreateItsCacheAfterRemoval() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KromoraAnalysisFence-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = PhotoAnalysisCache(directory: directory.appendingPathComponent("cache"))
        let classifier = GatedSceneClassifier()
        let coordinator = PhotoAnalysisCoordinator(
            engine: FakeRenderEngine(),
            maskStore: MaskStore(directory: directory.appendingPathComponent("masks")),
            cache: cache,
            maskProvider: CountingMaskProvider(gated: false),
            sceneClassifier: classifier,
            stages: [:]
        )
        let source = makeSource()
        let identity = source.cacheIdentity
        let key = AnalysisCacheKey(identity: identity, analysisVersion: .current)

        let pending = Task {
            try await coordinator.analyze(
                assetID: PhotoAssetID.data(Data([20, 21, 22])), source: source, level: .fast
            )
        }
        try await classifier.waitUntilStarted()
        // The photo is removed while its analysis is still computing.
        await coordinator.removeCaches(for: identity.assetID)
        await classifier.release()

        do {
            _ = try await pending.value
            XCTFail("analysis for a removed photo unexpectedly stored its result")
        } catch is CancellationError {
            // Expected: the write for the removed photo is refused and the analysis is abandoned.
        }
        let stored = try await cache.entry(for: key)
        XCTAssertNil(stored)
        await coordinator.shutdown()
    }

    func testRemovedAssetRefusesLaterMaskWrites() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KromoraMaskFence-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let coordinator = PhotoAnalysisCoordinator(
            maskStore: MaskStore(directory: directory.appendingPathComponent("masks")),
            cache: PhotoAnalysisCache(directory: directory.appendingPathComponent("cache")),
            maskProvider: CountingMaskProvider(gated: false),
            stages: [:]
        )
        let identity = makeSource().cacheIdentity
        let key = MaskCacheKey(
            identity: identity, kind: .subject, quality: .preview, providerVersion: "test"
        )
        await coordinator.removeCaches(for: identity.assetID)

        do {
            _ = try await coordinator.maskStore.store(
                try NormalizedMask(
                    size: PixelDimensions(width: 2, height: 2), values: [0, 0, 0, 0]
                ),
                for: key,
                quality: .preview
            )
            XCTFail("a mask write for a removed photo unexpectedly completed")
        } catch is CancellationError {
            // Expected: the removed photo's write is refused.
        }
        let present = await coordinator.maskStore.mask(for: key, quality: .preview)
        XCTAssertNil(present)
        await coordinator.shutdown()
    }

    private func makeSource() -> ImageSource {
        ImageSource(
            backing: .data(Data([0, 1, 2, 3])), kind: .standard,
            nativeExtent: CGSize(width: 32, height: 24)
        )
    }
}

/// Parks an analysis at its scene-classification stage, after its masks but before its result is
/// stored, until the test releases it. Bounded so a test that fails before `release()` cannot pin
/// the analysis for the rest of the run.
private actor GatedSceneClassifier: SceneClassifierProviding {
    private var started = false
    private var released = false

    func classifications(for image: AnalysisImage) async -> [SceneClassificationObservation]? {
        started = true
        let deadline = ContinuousClock.now + .seconds(30)
        while !released, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        return nil
    }

    func waitUntilStarted() async throws {
        try await pollUntil("scene classifier to start") { started }
    }

    func release() { released = true }
}

private actor CountingMaskProvider: SemanticMaskProviding {
    private(set) var callCount = 0
    private(set) var requested: [PhotoAnalysisStage] = []
    private(set) var wasCancelled = false
    private var started = false
    private let gated: Bool

    init(gated: Bool) {
        self.gated = gated
    }

    func mask(for kind: SemanticMaskKind, image: AnalysisImage, quality: MaskQuality) async throws -> RegionMask {
        callCount += 1
        requested.append(PhotoAnalysisStage(kind: kind, quality: quality))
        started = true
        guard gated else { return Self.makeMask(kind: kind, quality: quality, size: image.dimensions) }
        do {
            try await Task.sleep(for: .milliseconds(100))
        } catch is CancellationError {
            wasCancelled = true
            throw CancellationError()
        }
        return Self.makeMask(kind: kind, quality: quality, size: image.dimensions)
    }

    func waitUntilStarted() async throws {
        try await pollUntil("mask provider to start") { started }
    }

    private static func makeMask(
        kind: SemanticMaskKind, quality: MaskQuality, size: PixelDimensions
    ) -> RegionMask {
        let key = MaskCacheKey(
            assetID: .imported(UUID()),
            sourceFingerprint: .data(Data([42])),
            kind: kind,
            quality: quality,
            providerVersion: "test"
        )
        return RegionMask(
            kind: kind,
            bounds: NormalizedRect(x: 0, y: 0, width: 1, height: 1),
            quality: quality,
            reference: RegionMaskReference(cacheKey: key, size: size),
            confidence: 1,
            coverage: 1
        )
    }
}
