import CoreGraphics
import XCTest
@testable import KromoraKit

/// The movement ledger decides whether an interactive miss belongs to a moving control (KRMA-1263).
/// These tests pin its contract directly; the engine-level tests in
/// `RenderEngineProcessingPrefixAcceptanceTests` cover what the decision does to submissions.
final class InteractivePrefixMovementLedgerTests: TempDirectoryTestCase {
    private var sources: [RenderSourceFingerprint] = []

    override func setUpWithError() throws {
        try super.setUpWithError()
        // Source identity is a content hash, so each photo gets its own size and therefore pixels.
        sources = try (0..<(InteractivePrefixMovementLedger.capacity + 2)).map { index in
            let url = try Fixtures.writeGradientPNG(
                width: 8 + index, height: 8, named: "ledger-\(index).png", in: tempDirectory
            )
            return RenderSourceFingerprint(ImageSource(
                url: url, nativeExtent: CGSize(width: 8 + index, height: 8)
            ))
        }
    }

    func testFirstDecisionHasNoPredecessorAndIsNotMoving() {
        var ledger = InteractivePrefixMovementLedger()
        XCTAssertFalse(ledger.recordDecision(key(sources[0], value: "a")))
    }

    func testRepeatedKeyIsStableAndAChangedKeyIsMoving() {
        var ledger = InteractivePrefixMovementLedger()
        _ = ledger.recordDecision(key(sources[0], value: "a"))
        XCTAssertFalse(ledger.recordDecision(key(sources[0], value: "a")))
        XCTAssertTrue(ledger.recordDecision(key(sources[0], value: "b")))
    }

    func testAnotherPhotosDecisionDoesNotHideAMove() {
        var ledger = InteractivePrefixMovementLedger()
        _ = ledger.recordDecision(key(sources[0], value: "a"))
        _ = ledger.recordDecision(key(sources[1], value: "a"))
        XCTAssertTrue(ledger.recordDecision(key(sources[0], value: "b")))
        XCTAssertTrue(ledger.recordDecision(key(sources[1], value: "b")))
    }

    func testTheLedgerIsBoundedAndForgetsTheLeastRecentlyDecidedPhoto() {
        var ledger = InteractivePrefixMovementLedger()
        for index in 0..<InteractivePrefixMovementLedger.capacity {
            _ = ledger.recordDecision(key(sources[index], value: "a"))
        }
        // Refreshing photo 0 makes photo 1 the least recently decided.
        _ = ledger.recordDecision(key(sources[0], value: "a"))
        _ = ledger.recordDecision(key(sources[InteractivePrefixMovementLedger.capacity], value: "a"))

        XCTAssertTrue(ledger.recordDecision(key(sources[0], value: "b")),
                      "a recently decided photo keeps its history")
        XCTAssertFalse(ledger.recordDecision(key(sources[1], value: "b")),
                       "an evicted photo reads as stable on its next decision")
    }

    private func key(_ source: RenderSourceFingerprint, value: String) -> ProcessingPrefixCacheKey {
        ProcessingPrefixCacheKey(
            source: source, developHash: "d", upstreamHash: value,
            scale: RenderScaleKey(.preview(maxSize: CGSize(width: 64, height: 64))),
            sourceROI: nil, space: .sRGB, includePostRenderWhiteBalance: false, pipelineVersion: 1
        )
    }
}
