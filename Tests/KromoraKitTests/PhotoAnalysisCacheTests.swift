import Foundation
import XCTest

@testable import KromoraKit

final class PhotoAnalysisCacheTests: TempDirectoryTestCase {
    func testRoundTripPersistsAnalysisBySourceAndVersion() async throws {
        let cache = PhotoAnalysisCache(directory: tempDirectory)
        let key = makeKey(version: .current)
        let analysis = PhotoAnalysis(
            version: .current, globalTone: ToneStatistics(variant: .perceptual, mean: 0.4),
            colorStatistics: .neutral, quality: .globalOnly
        )

        try await cache.store(analysis, for: key)

        let reopened = PhotoAnalysisCache(directory: tempDirectory)
        let restored = try await reopened.analysis(for: key)
        XCTAssertEqual(restored, analysis)

        let nextVersion = AnalysisVersion(rawValue: key.analysisVersion.rawValue + 1)
        let invalidated = try await reopened.analysis(for: makeKey(version: nextVersion))
        XCTAssertNil(invalidated)
    }

    func testSourceKeyDoesNotIncludeEditDocumentState() {
        let source = PhotoSourceFingerprint.data(Data("same-source".utf8))
        let first = AnalysisCacheKey(
            assetID: PhotoAssetID.data(Data("same-source".utf8)),
            sourceFingerprint: source, analysisVersion: .current
        )
        // EditDocument fields are deliberately not accepted by AnalysisCacheKey, so changing any
        // creative adjustment leaves this source identity unchanged.
        let second = AnalysisCacheKey(
            assetID: first.assetID, sourceFingerprint: first.sourceFingerprint,
            analysisVersion: first.analysisVersion
        )
        XCTAssertEqual(first, second)
    }

    func testPortableIdentityKeyRoundTripsWithoutAPathComponent() async throws {
        let bytes = Data("relocatable-analysis".utf8)
        let identity = PortablePhotoIdentity(
            assetID: PortablePhotoAssetID(
                uuid: UUID(uuidString: "6A4E5D1B-1D55-4C43-9AE5-6E7F7C2B55AA")!
            ),
            sourceFingerprint: .data(
                bytes, sourceRevision: 3, decoderVersion: "analysis-decoder-v2",
                geometry: PhotoPixelDimensions(width: 40, height: 30)
            )
        )
        let key = AnalysisCacheKey(identity: identity, analysisVersion: .current)
        let encoded = try JSONEncoder().encode(key)

        XCTAssertFalse(String(decoding: encoded, as: UTF8.self).contains("/"))
        let decoded = try JSONDecoder().decode(AnalysisCacheKey.self, from: encoded)
        XCTAssertEqual(decoded, key)
        XCTAssertEqual(decoded.identity, identity)
    }

    func testCancelledWriteLeavesNoPartialEntry() async throws {
        let cache = PhotoAnalysisCache(directory: tempDirectory)
        let key = makeKey(version: .current)
        let analysis = PhotoAnalysis(
            globalTone: .neutral, colorStatistics: .neutral, quality: .globalOnly
        )
        let task = Task {
            try await cache.store(analysis, for: key)
        }
        task.cancel()
        do {
            try await task.value
            XCTFail("cancelled write unexpectedly completed")
        } catch is CancellationError {
            // Expected: the cache checks cancellation before replacing the entry.
        }
        let restored = try await cache.analysis(for: key)
        XCTAssertNil(restored)
    }

    func testRemoveOnlyDeletesOneAssetAndLeavesUnrelatedAnalysisIntact() async throws {
        let cache = PhotoAnalysisCache(directory: tempDirectory)
        let first = makeKey(version: .current)
        let other = AnalysisCacheKey(
            assetID: PhotoAssetID.data(Data("other-asset".utf8)),
            sourceFingerprint: PhotoSourceFingerprint.data(Data("other-source".utf8)),
            analysisVersion: .current
        )
        let analysis = PhotoAnalysis(
            version: .current, globalTone: .neutral, colorStatistics: .neutral,
            quality: .globalOnly
        )
        try await cache.store(analysis, for: first)
        try await cache.store(analysis, for: other)

        try await cache.remove(for: first.assetID)

        let firstAfterRemoval = try await cache.analysis(for: first)
        let otherAfterRemoval = try await cache.analysis(for: other)
        XCTAssertNil(firstAfterRemoval)
        XCTAssertEqual(otherAfterRemoval, analysis)
    }

    func testWriteAfterRemovalIsRefusedSoPendingAnalysisCannotRecreateTheEntry() async throws {
        let cache = PhotoAnalysisCache(directory: tempDirectory)
        let key = makeKey(version: .current)
        let analysis = PhotoAnalysis(
            globalTone: .neutral, colorStatistics: .neutral, quality: .globalOnly
        )
        try await cache.store(analysis, for: key)

        try await cache.remove(for: key.identity.assetID)
        do {
            try await cache.store(analysis, for: key)
            XCTFail("a write for a removed asset unexpectedly completed")
        } catch is CancellationError {
            // Expected: the removed asset's pending write is abandoned.
        }

        let restored = try await cache.analysis(for: key)
        XCTAssertNil(restored)
    }

    func testReadNormalizesAlteredNestedFactsAndMissesOnMalformedShape() async throws {
        let cache = PhotoAnalysisCache(directory: tempDirectory)
        let key = makeKey(version: .current)
        let analysis = PhotoAnalysis(
            version: .current, globalTone: ToneStatistics(mean: 0.4),
            colorStatistics: .neutral, quality: .globalOnly
        )
        try await cache.store(analysis, for: key)
        let file = try XCTUnwrap(FileManager.default.enumerator(
            at: tempDirectory, includingPropertiesForKeys: nil
        )?.compactMap { $0 as? URL }.first { $0.pathExtension == "json" })
        let original = try Data(contentsOf: file)

        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: original) as? [String: Any])
        var persisted = try XCTUnwrap(root["analysis"] as? [String: Any])
        var tone = try XCTUnwrap(persisted["globalTone"] as? [String: Any])
        tone["mean"] = 7.0
        tone["shadowClippingFraction"] = -2.0
        persisted["globalTone"] = tone
        var color = try XCTUnwrap(persisted["colorStatistics"] as? [String: Any])
        color["meanRGB"] = [-1.0, 0.5, 3.0]
        persisted["colorStatistics"] = color
        root["analysis"] = persisted
        try JSONSerialization.data(withJSONObject: root).write(to: file)

        let restored = try await cache.analysis(for: key)
        XCTAssertEqual(restored?.globalTone.mean, 1)
        XCTAssertEqual(restored?.globalTone.shadowClippingFraction, 0)
        XCTAssertEqual(restored?.colorStatistics.meanRGB, SIMD3<Float>(0, 0.5, 1))

        tone["mean"] = "not a number"
        persisted["globalTone"] = tone
        root["analysis"] = persisted
        try JSONSerialization.data(withJSONObject: root).write(to: file)
        let miss = try await cache.analysis(for: key)
        XCTAssertNil(miss)
    }

    private func makeKey(version: AnalysisVersion) -> AnalysisCacheKey {
        let bytes = Data("cache-test-source".utf8)
        return AnalysisCacheKey(
            assetID: PhotoAssetID.data(bytes),
            sourceFingerprint: PhotoSourceFingerprint.data(bytes),
            analysisVersion: version
        )
    }
}
