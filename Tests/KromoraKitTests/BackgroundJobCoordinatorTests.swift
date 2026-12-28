import Foundation
import XCTest

@testable import KromoraKit

/// KRMA-1366 (P4-23): background admission of export jobs, with a fake system scheduler. The
/// jobs run through the real workflow and ledger over a fake renderer.
@MainActor
final class BackgroundJobCoordinatorTests: TempDirectoryTestCase {
    private final class Grant: ContinuedProcessingGrant {
        private(set) var progress: [Int] = []
        private(set) var results: [Bool] = []
        func report(completed: Int, total: Int) { progress.append(completed) }
        func finish(success: Bool) { results.append(success) }
    }

    private final class Scheduler: ContinuedProcessingScheduling {
        var isSupported = true
        var supportsGPU = true
        var declines = false
        private(set) var requests: [ContinuedProcessingRequest] = []
        private(set) var grants: [Grant] = []
        private var expirations: [@MainActor () -> Void] = []

        func submit(
            _ request: ContinuedProcessingRequest,
            onExpiration: @escaping @MainActor () -> Void
        ) -> (any ContinuedProcessingGrant)? {
            requests.append(request)
            guard !declines else { return nil }
            let grant = Grant()
            grants.append(grant)
            expirations.append(onExpiration)
            return grant
        }

        func expire() { expirations.last?() }
    }

    private final class Delivery: ExportDelivering {
        func chooseBatchExport(_ setup: BatchExportSetup) async -> BatchExportChoice? { nil }
        func chooseExternalEditorFile(suggestedName: String, directory: URL?) async -> URL? { nil }
        func confirmOriginalBundleMetadata(
            message: String, informativeText: String, buttons: [String]
        ) async -> Bool { false }
        func chooseOriginalBundleLocation(directory: URL?) async -> URL? { nil }
        func openInExternalEditor(_ url: URL) {}
        func presentShare(_ share: ExportShare) -> Bool { false }
        func writeToPasteboard(_ images: [Data]) -> Bool { false }
    }

    private struct Harness {
        let ledger: ExportJobLedger
        let engine: FakeRenderEngine
        let export: ExportCoordinator
        let workflow: ExportWorkflowCoordinator
        let background: BackgroundJobCoordinator

        @MainActor var job: BackgroundJob? { export.jobs.values.first?.background }
        @MainActor var states: [LedgerExportItem.State] {
            ledger.exports.first?.items.map(\.state) ?? []
        }
    }

    private let scheduler = Scheduler()

    private func harness(enabled: Bool) -> Harness {
        let ledger = ExportJobLedger(directory: tempDirectory.appendingPathComponent("Jobs"))
        let engine = FakeRenderEngine()
        let export = ExportCoordinator(engine: engine, photosDelivery: nil)
        let background = BackgroundJobCoordinator(
            scheduler: scheduler, isContinuationEnabled: enabled)
        export.backgroundJobs = background
        let workflow = ExportWorkflowCoordinator(
            export: export, delivery: Delivery(), ledger: ledger)
        return Harness(
            ledger: ledger, engine: engine, export: export, workflow: workflow,
            background: background)
    }

    private func batch(_ names: [String] = ["a", "b"]) throws -> ExportBatchRequest {
        ExportBatchRequest(
            items: try names.map {
                let url = tempDirectory.appendingPathComponent("\($0).jpg")
                try Data($0.utf8).write(to: url)
                return ExportCoordinator.BatchItem(
                    url: url, data: nil, name: $0,
                    assetID: PhotoAssetID(rawValue: $0), document: EditDocument())
            },
            document: EditDocument(), lut: nil)
    }

    /// Starts a batch whose first render is parked inside the renderer.
    private func startParkedBatch(
        _ harness: Harness
    ) async throws -> Task<StagedBatchExport?, any Error> {
        await harness.engine.gateNextEncode()
        let request = try batch()
        let task = Task { @MainActor in
            try await harness.workflow.stageBatchExport(request: request, options: ExportOptions())
        }
        try await waitUntil("first render") { await harness.engine.activeEncodes == 1 }
        return task
    }

    private func waitUntil(
        _ description: String, _ condition: @MainActor () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while await !condition() {
            if ContinuousClock.now >= deadline {
                throw TestSynchronizationError.timedOut(description, "condition did not settle")
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func files(in directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
    }

    private func assertComplete(
        _ staged: StagedBatchExport?, _ harness: Harness, file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let staged = try XCTUnwrap(staged, file: file, line: line)
        XCTAssertEqual(staged.outcome.exported, 2, file: file, line: line)
        XCTAssertEqual(staged.outcome.failed, 0, file: file, line: line)
        XCTAssertEqual(harness.states, [.staged, .staged], file: file, line: line)
        XCTAssertEqual(
            files(in: staged.directory), staged.files.map(\.url.lastPathComponent).sorted(),
            "no partial output", file: file, line: line)
    }

    func testContinuationIsOffByDefaultAndBackgroundingHoldsAtTheNextItem() async throws {
        XCTAssertFalse(BackgroundContinuationPolicy.isEnabledByDefault)
        let harness = harness(enabled: BackgroundContinuationPolicy.isEnabledByDefault)
        let task = try await startParkedBatch(harness)

        harness.background.didEnterBackground()
        await harness.engine.releaseEncode()
        try await waitUntil("held") { harness.job?.isHeld == true }
        XCTAssertEqual(harness.states, [.staged, .pending], "checkpointed while held")
        let renders = await harness.engine.encodeRequests.count
        XCTAssertEqual(renders, 1)
        XCTAssertTrue(scheduler.requests.isEmpty)

        harness.background.willEnterForeground()
        try assertComplete(try await task.value, harness)
    }

    func testRenderBrokenBySuspensionIsRedoneInsteadOfFailed() async throws {
        let harness = harness(enabled: false)
        let task = try await startParkedBatch(harness)

        harness.background.didEnterBackground()
        await harness.engine.failEncoding(true)
        await harness.engine.releaseEncode()
        try await waitUntil("held") { harness.job?.isHeld == true }
        XCTAssertEqual(harness.states, [.pending, .pending])

        await harness.engine.failEncoding(false)
        harness.background.willEnterForeground()
        try assertComplete(try await task.value, harness)
    }

    func testGrantContinuesInTheBackgroundAndReportsProgress() async throws {
        let harness = harness(enabled: true)
        let task = try await startParkedBatch(harness)

        harness.background.didEnterBackground()
        await harness.engine.releaseEncode()
        try assertComplete(try await task.value, harness)
        let grant = try XCTUnwrap(scheduler.grants.first)
        XCTAssertEqual(scheduler.requests.first?.itemCount, 2)
        XCTAssertEqual(grant.progress, [1, 2, 2])
        XCTAssertEqual(grant.results, [true])
    }

    func testExpirationDiscardsTheItemInFlightAndResumesInTheForeground() async throws {
        let harness = harness(enabled: true)
        let task = try await startParkedBatch(harness)

        harness.background.didEnterBackground()
        scheduler.expire()
        await harness.engine.releaseEncode()
        try await waitUntil("held") { harness.job?.isHeld == true }
        XCTAssertEqual(harness.states, [.pending, .pending])
        XCTAssertEqual(scheduler.grants.first?.results, [false])
        let directory = harness.ledger.directory(
            for: try XCTUnwrap(harness.ledger.exports.first))
        XCTAssertEqual(files(in: directory), [], "the abandoned item left nothing")

        harness.background.willEnterForeground()
        try assertComplete(try await task.value, harness)
        XCTAssertEqual(scheduler.grants.first?.results, [false], "returned once")
    }

    func testDeclinedUnsupportedAndCPUOnlySchedulersKeepTheForegroundRoute() async throws {
        for configure in [
            { (scheduler: Scheduler) in scheduler.declines = true },
            { $0.isSupported = false },
            { $0.supportsGPU = false },
        ] {
            scheduler.declines = false
            scheduler.isSupported = true
            scheduler.supportsGPU = true
            configure(scheduler)
            let coordinator = BackgroundJobCoordinator(
                scheduler: scheduler, isContinuationEnabled: true)
            let job = coordinator.begin(
                ContinuedProcessingRequest(title: "Export", itemCount: 1))
            XCTAssertFalse(job.hasGrant)
            coordinator.didEnterBackground()
            XCTAssertFalse(job.mayRun)
            coordinator.willEnterForeground()
            XCTAssertTrue(job.mayRun)
            job.finish(success: true)
        }
    }

    func testCancellingAHeldJobLeavesCancelledReceiptsAndNoPartialOutput() async throws {
        let harness = harness(enabled: false)
        let task = try await startParkedBatch(harness)

        harness.background.didEnterBackground()
        await harness.engine.releaseEncode()
        try await waitUntil("held") { harness.job?.isHeld == true }
        harness.export.cancelBatchExport()

        let result = try await task.value
        let staged = try XCTUnwrap(result)
        XCTAssertTrue(staged.outcome.cancelled)
        XCTAssertEqual(harness.states, [.staged, .cancelled])
        XCTAssertEqual(files(in: staged.directory), staged.files.map(\.url.lastPathComponent))
        XCTAssertFalse(harness.export.isExporting)
    }

    func testCancellingAGrantedJobReturnsItsGrant() async throws {
        let harness = harness(enabled: true)
        let task = try await startParkedBatch(harness)

        harness.export.cancelBatchExport()
        await harness.engine.releaseEncode()
        _ = try await task.value
        XCTAssertEqual(scheduler.grants.first?.results, [false])
        XCTAssertTrue(harness.ledger.exports.isEmpty, "nothing was rendered, so nothing to resume")
    }

    func testQuitWhileHeldKeepsReceiptsForTheNextLaunch() async throws {
        let harness = harness(enabled: false)
        let task = try await startParkedBatch(harness)

        harness.background.didEnterBackground()
        await harness.engine.releaseEncode()
        try await waitUntil("held") { harness.job?.isHeld == true }
        await harness.export.shutdown()
        _ = try await task.value

        let relaunched = self.harness(enabled: false)
        XCTAssertEqual(relaunched.states, [.staged, .pending])
    }

    func testSingleExportBrokenByExpirationRendersAgainIntoOneFile() async throws {
        let harness = harness(enabled: true)
        let url = tempDirectory.appendingPathComponent("one.jpg")
        try Data("one".utf8).write(to: url)
        await harness.engine.gateNextEncode()
        let task = Task { @MainActor in
            await harness.workflow.stageSingleExport(
                request: ExportSingleRequest(
                    assetID: PhotoAssetID(rawValue: "one"),
                    source: ImageSource(url: url, nativeExtent: .zero), document: EditDocument(),
                    lut: nil, baseName: "one"),
                options: ExportOptions(), fileName: "one.jpg")
        }
        try await waitUntil("render") { await harness.engine.activeEncodes == 1 }

        harness.background.didEnterBackground()
        scheduler.expire()
        await harness.engine.releaseEncode()
        try await waitUntil("held") { harness.job?.isHeld == true }
        XCTAssertEqual(files(in: harness.ledger.stagingRoot), [])

        harness.background.willEnterForeground()
        let result = await task.value
        let staged = try XCTUnwrap(result)
        XCTAssertEqual(files(in: harness.ledger.stagingRoot).count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.fileURL.path))
        XCTAssertEqual(harness.states, [.staged])
    }
}
