import Foundation
import XCTest

@testable import KromoraKit

/// Crashes are simulated by copying the ledger directory at a receipt boundary and opening a new
/// ledger and workflow over that copy, so the second "launch" sees exactly what was on disk.
@MainActor
final class ExportJobLedgerTests: TempDirectoryTestCase {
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

    private final class Destination: ExportWorkflowDestination {
        var exportSelectionCount = 0
        var exportActiveAssetID: PhotoAssetID?
        var exportSourceName = ""
        var exportSingleRequest: ExportSingleRequest?
        var exportLibraryID: UUID? = UUID(uuidString: "11111111-1111-1111-1111-111111111111")
        func exportBatchRequest(selectedOnly: Bool) -> ExportBatchRequest {
            ExportBatchRequest(items: [], document: EditDocument(), lut: nil)
        }
        func setExportStatus(_ message: String) {}
        func presentExportError(_ message: String) {}
    }

    /// The external Photos library: what it holds survives a simulated crash.
    private final class Photos: PhotosDelivering {
        var added: [String] = []
        var denies = false
        var beforeCommit: (@MainActor () -> Void)?
        var afterCommit: (@MainActor () -> Void)?

        func deliver(
            fileURL: URL, filename: String, format: ExportFormat, options: PhotosExportOptions
        ) async throws -> PhotosDeliveryResult {
            try await deliverAddOnly(fileURL: fileURL, filename: filename, format: format)
        }

        func deliverAddOnly(
            fileURL: URL, filename: String, format: ExportFormat
        ) async throws -> PhotosDeliveryResult {
            if denies { throw PhotosDeliveryError.authorization(.denied) }
            beforeCommit?()
            added.append(filename)
            afterCommit?()
            return PhotosDeliveryResult()
        }
    }

    private struct Launch {
        let ledger: ExportJobLedger
        let engine: FakeRenderEngine
        let export: ExportCoordinator
        let workflow: ExportWorkflowCoordinator
        let destination: Destination
    }

    private let photos = Photos()

    private func launch(_ directory: URL) -> Launch {
        let ledger = ExportJobLedger(directory: directory)
        let engine = FakeRenderEngine()
        let export = ExportCoordinator(engine: engine, photosDelivery: photos)
        let destination = Destination()
        let workflow = ExportWorkflowCoordinator(
            export: export, delivery: Delivery(), destination: destination, ledger: ledger)
        return Launch(
            ledger: ledger, engine: engine, export: export, workflow: workflow,
            destination: destination)
    }

    private var ledgerDirectory: URL { tempDirectory.appendingPathComponent("Jobs") }

    private func request(_ names: [String] = ["a", "b"]) -> ExportBatchRequest {
        ExportBatchRequest(
            items: names.map {
                ExportCoordinator.BatchItem(
                    url: nil, data: Data($0.utf8), name: $0,
                    assetID: PhotoAssetID(rawValue: $0), document: EditDocument())
            },
            document: EditDocument(), lut: nil)
    }

    private func copyOfDisk(_ label: String) -> URL {
        let copy = tempDirectory.appendingPathComponent("crash-\(label)-\(UUID().uuidString)")
        do {
            try FileManager.default.copyItem(at: ledgerDirectory, to: copy)
        } catch {
            XCTFail("Could not copy the ledger: \(error)")
        }
        return copy
    }

    private func files(in directory: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).sorted()
    }

    /// Ledger items carry no in-memory bytes, so resumed items need a file to read.
    private func urlRequest(_ names: [String]) throws -> ExportBatchRequest {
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

    func testCrashAtEveryRenderReceiptRendersOnlyUnfinishedItemsAndLeavesNoPartials() async throws {
        let first = launch(ledgerDirectory)
        var crashes: [(URL, Int)] = []
        first.ledger.didPersist = { [unowned self] in
            let job = first.ledger.exports.first
            let done = job?.items.filter { $0.state == .staged }.count ?? 0
            crashes.append((copyOfDisk("render"), done))
        }
        _ = try await first.workflow.stageBatchExport(
            request: try urlRequest(["a", "b", "c"]), options: ExportOptions())
        first.ledger.didPersist = nil
        XCTAssertEqual(crashes.map(\.1), [0, 1, 2, 3], "admission, then one receipt per item")

        for (disk, completed) in crashes {
            // A partial encode and an unreceipted output, as a crash mid-item leaves them.
            let crashed = ExportJobLedger(directory: disk)
            let directory = crashed.directory(for: try XCTUnwrap(crashed.exports.first))
            try Data("junk".utf8).write(to: directory.appendingPathComponent(".x.partial"))

            let next = launch(disk)
            let job = try XCTUnwrap(next.workflow.resumableExport())
            let resumed = try await next.workflow.resumeExport(job.id)
            let staged = try XCTUnwrap(resumed?.staged)
            let rendered = await next.engine.encodeRequests.count
            XCTAssertEqual(rendered, 3 - completed, "completed items are not redone")
            XCTAssertEqual(staged.files.map(\.index), [0, 1, 2])
            XCTAssertEqual(
                files(in: staged.directory), staged.files.map(\.url.lastPathComponent).sorted())
            XCTAssertTrue(photos.added.isEmpty, "resuming never delivers")
        }
    }

    func testCrashAtEveryPhotosBoundaryNeverDeliversTwice() async throws {
        let first = launch(ledgerDirectory)
        let staging = try await first.workflow.stageBatchExport(
            request: try urlRequest(["a", "b"]), options: ExportOptions())
        let staged = try XCTUnwrap(staging)
        var crashes: [(URL, [String])] = []
        let capture: @MainActor () -> Void = { [unowned self] in
            crashes.append((copyOfDisk("photos"), photos.added))
        }
        first.ledger.didPersist = capture
        photos.beforeCommit = capture
        photos.afterCommit = capture
        _ = await first.workflow.deliverStagedBatchToPhotos(staged)
        first.ledger.didPersist = nil
        photos.beforeCommit = nil
        photos.afterCommit = nil
        XCTAssertEqual(photos.added.count, 2)
        XCTAssertGreaterThanOrEqual(crashes.count, 8)

        for (disk, addedAtCrash) in crashes {
            photos.added = addedAtCrash
            let next = launch(disk)
            // The final boundary has already removed the finished job.
            guard let job = next.workflow.resumableExport() else { continue }
            let resumed = try await next.workflow.resumeExport(job.id)
            let restored = try XCTUnwrap(resumed)
            _ = await next.workflow.deliverStagedBatchToPhotos(restored.staged)
            XCTAssertEqual(Set(photos.added).count, photos.added.count, "no duplicate delivery")
            let unresolved = restored.photos.unconfirmed.count
            XCTAssertGreaterThanOrEqual(photos.added.count, 2 - unresolved)
        }
    }

    func testInterruptedPhotosItemNeedsConfirmationThenRetriesOrSkips() async throws {
        let first = launch(ledgerDirectory)
        let staging = try await first.workflow.stageBatchExport(
            request: try urlRequest(["a", "b"]), options: ExportOptions())
        var crash: URL?
        photos.beforeCommit = { [unowned self] in
            if crash == nil { crash = copyOfDisk("intent") }
        }
        _ = await first.workflow.deliverStagedBatchToPhotos(try XCTUnwrap(staging))
        photos.beforeCommit = nil

        for retry in [true, false] {
            photos.added = []
            let disk = tempDirectory.appendingPathComponent("answer-\(retry)")
            try FileManager.default.copyItem(at: try XCTUnwrap(crash), to: disk)
            let next = launch(disk)
            let job = try XCTUnwrap(next.workflow.resumableExport())
            let resumed = try await next.workflow.resumeExport(job.id)
            let restored = try XCTUnwrap(resumed)
            XCTAssertEqual(restored.photos.unconfirmed, [0])
            var delivered = await next.workflow.deliverStagedBatchToPhotos(restored.staged)
            XCTAssertEqual(delivered.unconfirmed, [0])
            XCTAssertEqual(photos.added.count, 1, "only the item never attempted")
            XCTAssertNotNil(next.ledger.export(job.id), "the question is still open")

            next.workflow.resolveUnconfirmedPhotos(restored.staged, item: 0, retry: retry)
            delivered = await next.workflow.deliverStagedBatchToPhotos(restored.staged)
            XCTAssertEqual(photos.added.count, retry ? 2 : 1)
            XCTAssertEqual(delivered.skipped, retry ? [] : [0])
            XCTAssertNil(next.ledger.export(job.id))
            XCTAssertFalse(FileManager.default.fileExists(atPath: restored.staged.directory.path))
        }
    }

    func testRevokedPhotosAccessStaysRetryableAcrossRelaunch() async throws {
        let first = launch(ledgerDirectory)
        let staging = try await first.workflow.stageBatchExport(
            request: try urlRequest(["a"]), options: ExportOptions())
        photos.denies = true
        _ = await first.workflow.deliverStagedBatchToPhotos(try XCTUnwrap(staging))
        await first.export.shutdown()
        first.workflow.shutdown()

        let next = launch(ledgerDirectory)
        let job = try XCTUnwrap(next.workflow.resumableExport())
        XCTAssertEqual(job.items.map(\.state), [.photosFailed])
        let resumed = try await next.workflow.resumeExport(job.id)
        let restored = try XCTUnwrap(resumed)
        XCTAssertNotNil(restored.photos.failures[0])
        photos.denies = false
        let delivered = await next.workflow.deliverStagedBatchToPhotos(restored.staged)
        XCTAssertEqual(delivered.added, [0])
        XCTAssertEqual(photos.added.count, 1)
        XCTAssertNil(next.ledger.export(job.id))
    }

    func testUnreadableSourceFailsItsItemAndRetriesWhenItReturns() async throws {
        let first = launch(ledgerDirectory)
        let request = try urlRequest(["a", "b"])
        var admitted: URL?
        first.ledger.didPersist = { [unowned self] in
            if admitted == nil { admitted = copyOfDisk("admitted") }
        }
        _ = try await first.workflow.stageBatchExport(request: request, options: ExportOptions())

        let next = launch(try XCTUnwrap(admitted))
        await next.engine.failEncoding(true)
        let job = try XCTUnwrap(next.workflow.resumableExport())
        let failedResume = try await next.workflow.resumeExport(job.id)
        XCTAssertEqual(failedResume?.staged.outcome.failed, 2)
        XCTAssertEqual(next.ledger.export(job.id)?.items.map(\.state), [.failed, .failed])
        await next.engine.failEncoding(false)
        let retried = try await next.workflow.resumeExport(job.id, retryingFailed: true)
        XCTAssertEqual(retried?.staged.files.map(\.index), [0, 1])
    }

    func testQuitDuringRenderKeepsUnfinishedItemsAndOtherLibrariesAreNotOffered() async throws {
        let first = launch(ledgerDirectory)
        first.ledger.didPersist = {
            if first.ledger.exports.first?.items.first?.state == .staged {
                first.export.beginShutdown()
                first.export.cancelBatchExport()
            }
        }
        let staged = try await first.workflow.stageBatchExport(
            request: try urlRequest(["a", "b"]), options: ExportOptions())
        XCTAssertNil(staged)
        first.workflow.shutdown()

        let elsewhere = launch(ledgerDirectory)
        elsewhere.destination.exportLibraryID = UUID()
        XCTAssertNil(elsewhere.workflow.resumableExport())

        let next = launch(ledgerDirectory)
        let job = try XCTUnwrap(next.workflow.resumableExport())
        XCTAssertEqual(job.items.map(\.state), [.staged, .pending])
    }

    func testSingleExportInterruptedInPhotosIsNotAddedAgain() async throws {
        let first = launch(ledgerDirectory)
        let url = tempDirectory.appendingPathComponent("one.jpg")
        try Data("one".utf8).write(to: url)
        let staging = await first.workflow.stageSingleExport(
            request: ExportSingleRequest(
                assetID: PhotoAssetID(rawValue: "one"),
                source: ImageSource(url: url, nativeExtent: .zero), document: EditDocument(),
                lut: nil, baseName: "one"),
            options: ExportOptions(), fileName: "one.jpg")
        let staged = try XCTUnwrap(staging)
        var crash: URL?
        photos.afterCommit = { [unowned self] in crash = copyOfDisk("single") }
        _ = try await first.workflow.deliverStagedSingleExportToPhotos(staged)
        XCTAssertTrue(first.ledger.exports.isEmpty)

        let next = launch(try XCTUnwrap(crash))
        let job = try XCTUnwrap(next.workflow.resumableExport())
        let resumed = try await next.workflow.resumeExport(job.id)
        let restored = try XCTUnwrap(resumed)
        XCTAssertEqual(restored.photos.unconfirmed, [0])
        _ = await next.workflow.deliverStagedBatchToPhotos(restored.staged)
        XCTAssertEqual(photos.added, ["one.jpg"])
        next.workflow.discardResumableExport(job.id)
        XCTAssertNil(next.workflow.resumableExport())
    }

    func testCorruptLedgerStartsEmptyAndNewerVersionIsLeftAlone() throws {
        let file = ledgerDirectory.appendingPathComponent("ExportJobLedger.json")
        let staging = ledgerDirectory.appendingPathComponent("Staging/orphan")
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

        try Data(#"{"version":99}"#.utf8).write(to: file)
        let newer = ExportJobLedger(directory: ledgerDirectory)
        XCTAssertThrowsError(
            try newer.save(
                LedgerExportJob(options: ExportOptions(), directoryName: "x", items: [])))
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), #"{"version":99}"#)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staging.path))

        try Data("not json".utf8).write(to: file)
        XCTAssertTrue(ExportJobLedger(directory: ledgerDirectory).exports.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
    }

    func testUnsafeStagingAndOutputNamesAreRejectedWithoutEscapingStagingRoot() throws {
        struct Stored: Encodable {
            let version: Int
            let exports: [LedgerExportJob]
            let transfers: [LedgerTransferJob]
        }

        let outside = ledgerDirectory.appendingPathComponent("keep.txt")
        try FileManager.default.createDirectory(
            at: ledgerDirectory, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: outside)
        let safeDirectory = ExportJobLedger(directory: ledgerDirectory).stagingRoot
            .appendingPathComponent("recorded", isDirectory: true)
        try FileManager.default.createDirectory(
            at: safeDirectory, withIntermediateDirectories: true)
        let malicious = LedgerExportJob(
            options: ExportOptions(), directoryName: "..", items: [])
        let badOutput = LedgerExportJob(
            options: ExportOptions(), directoryName: "recorded",
            items: [
                LedgerExportItem(
                    name: "photo", document: EditDocument(), outputName: "../keep.txt",
                    state: .staged)
            ])
        let data = try JSONEncoder().encode(
            Stored(
                version: ExportJobLedger.currentVersion, exports: [malicious, badOutput],
                transfers: []))
        try data.write(to: ledgerDirectory.appendingPathComponent("ExportJobLedger.json"))

        let loaded = ExportJobLedger(directory: ledgerDirectory)

        XCTAssertTrue(loaded.exports.isEmpty)
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "keep")
        XCTAssertFalse(FileManager.default.fileExists(atPath: safeDirectory.path))
        XCTAssertThrowsError(
            try loaded.save(
                LedgerExportJob(options: ExportOptions(), directoryName: "../keep.txt", items: [])))
    }
}
