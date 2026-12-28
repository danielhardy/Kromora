import AppKit
import SwiftUI
import XCTest

@testable import KromoraKit

@MainActor
final class ExportWorkflowCoordinatorTests: XCTestCase {
    private final class Destination: ExportWorkflowDestination {
        var exportSelectionCount = 0
        var exportActiveAssetID: PhotoAssetID?
        var exportSourceName = ""
        var exportSingleRequest: ExportSingleRequest?
        var batch = ExportBatchRequest(items: [], document: EditDocument(), lut: nil)
        var selectedOnlyCalls: [Bool] = []
        var statuses: [String] = []
        var errors: [String] = []

        func exportBatchRequest(selectedOnly: Bool) -> ExportBatchRequest {
            selectedOnlyCalls.append(selectedOnly)
            return batch
        }
        func setExportStatus(_ message: String) { statuses.append(message) }
        func presentExportError(_ message: String) { errors.append(message) }
    }

    private final class PhotosDelivery: PhotosDelivering {
        var shouldFail = false
        var failingNames: Set<String> = []
        var whileDelivering: (@MainActor () async -> Void)?
        var deliveries: [(URL, String, ExportFormat)] = []

        func deliver(
            fileURL: URL, filename: String, format: ExportFormat, options: PhotosExportOptions
        ) async throws -> PhotosDeliveryResult {
            throw PhotosDeliveryError.libraryUnavailable("the read/write path is not used")
        }

        func deliverAddOnly(
            fileURL: URL, filename: String, format: ExportFormat
        ) async throws -> PhotosDeliveryResult {
            deliveries.append((fileURL, filename, format))
            await whileDelivering?()
            if shouldFail || failingNames.contains(filename) {
                throw PhotosDeliveryError.libraryUnavailable("Photos is unavailable")
            }
            return PhotosDeliveryResult(assetAdded: true)
        }
    }

    private func makeWorkflow(
        shareRoot: URL? = nil, sheets: any AppKitPanelPresenting = FakeSheets()
    ) -> (ExportWorkflowCoordinator, Destination) {
        let destination = Destination()
        let workflow = ExportWorkflowCoordinator(
            export: ExportCoordinator(engine: FakeRenderEngine(), photosDelivery: nil),
            delivery: AppKitExportDelivery(sheets: sheets),
            destination: destination,
            shareRoot: shareRoot
                ?? FileManager.default.temporaryDirectory
                .appendingPathComponent("KromoraShareTests-\(UUID().uuidString)", isDirectory: true)
        )
        return (workflow, destination)
    }

    private func emptyRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("KromoraBatchStaging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func batchRequest() -> ExportWorkflowCoordinator.BatchRequest {
        let items = ["one", "two"].enumerated().map { index, name in
            ExportCoordinator.BatchItem(url: nil, data: Data([UInt8(index + 1)]), name: name)
        }
        return ExportWorkflowCoordinator.BatchRequest(
            items: items, document: EditDocument(), lut: nil)
    }

    private func makeBatchWorkflow(
        photos: PhotosDelivery
    ) throws -> (ExportWorkflowCoordinator, ExportWorkflowCoordinator.BatchRequest) {
        let workflow = ExportWorkflowCoordinator(
            export: ExportCoordinator(engine: FakeRenderEngine(), photosDelivery: photos),
            delivery: AppKitExportDelivery(), destination: Destination(),
            stagingRoot: try emptyRoot())
        return (workflow, batchRequest())
    }

    func testStagedBatchPhotosFailureStaysOnItsItemAndRetryAddsOnlyThatFile() async throws {
        let photos = PhotosDelivery()
        photos.failingNames = ["two.png"]
        let (workflow, request) = try makeBatchWorkflow(photos: photos)
        let result = try await workflow.stageBatchExport(
            request: request, options: ExportOptions(format: .png))
        let staged = try XCTUnwrap(result)
        XCTAssertEqual(staged.files.map(\.url.lastPathComponent), ["one.png", "two.png"])

        let first = await workflow.deliverStagedBatchToPhotos(staged)
        XCTAssertEqual(first.added, [0])
        XCTAssertEqual(Array(first.failures.keys), [1])
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.files[1].url.path))

        photos.failingNames = []
        let second = await workflow.deliverStagedBatchToPhotos(staged)
        XCTAssertEqual(second, BatchPhotosResult(added: [0, 1], failures: [:]))
        XCTAssertEqual(photos.deliveries.map(\.1), ["one.png", "two.png", "two.png"])
        XCTAssertNil(workflow.stagedBatchExport)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.directory.path))
    }

    func testStagedBatchIsKeptUntilShareSucceedsAndRemovedOnDiscardOrShutdown() async throws {
        let (workflow, request) = try makeBatchWorkflow(photos: PhotosDelivery())
        let options = ExportOptions(format: .png)
        let result = try await workflow.stageBatchExport(request: request, options: options)
        let shared = try XCTUnwrap(result)

        XCTAssertNil(
            workflow.finishStagedBatchDelivery(
                shared, completed: false, error: CocoaError(.userCancelled)))
        XCTAssertNotNil(
            workflow.finishStagedBatchDelivery(
                shared, completed: false, error: CocoaError(.fileWriteNoPermission)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: shared.directory.path))
        XCTAssertNil(workflow.finishStagedBatchDelivery(shared, completed: true, error: nil))
        XCTAssertFalse(FileManager.default.fileExists(atPath: shared.directory.path))

        let discardedResult = try await workflow.stageBatchExport(
            request: request, options: options)
        let discarded = try XCTUnwrap(discardedResult)
        workflow.discardStagedBatchExport()
        XCTAssertFalse(FileManager.default.fileExists(atPath: discarded.directory.path))

        let lastResult = try await workflow.stageBatchExport(request: request, options: options)
        let last = try XCTUnwrap(lastResult)
        workflow.shutdown()
        XCTAssertFalse(FileManager.default.fileExists(atPath: last.directory.path))
    }

    func testStagedBatchDiscardedDuringPhotosDeliveryIsRemovedAfterwards() async throws {
        let photos = PhotosDelivery()
        let (workflow, request) = try makeBatchWorkflow(photos: photos)
        let result = try await workflow.stageBatchExport(
            request: request, options: ExportOptions(format: .png))
        let staged = try XCTUnwrap(result)
        var existedWhileReading = false
        photos.whileDelivering = {
            workflow.discardStagedBatchExport()
            existedWhileReading = FileManager.default.fileExists(atPath: staged.files[0].url.path)
        }

        _ = await workflow.deliverStagedBatchToPhotos(staged)

        XCTAssertTrue(existedWhileReading)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.directory.path))
    }

    func testCancellingAStagedBatchKeepsOnlyCommittedFiles() async throws {
        let engine = FakeRenderEngine()
        await engine.gateEncodeAfterFirst()
        let export = ExportCoordinator(engine: engine, photosDelivery: nil)
        let root = try emptyRoot()
        let workflow = ExportWorkflowCoordinator(
            export: export, delivery: AppKitExportDelivery(), destination: Destination(),
            stagingRoot: root)
        let request = batchRequest()
        let task = Task {
            try await workflow.stageBatchExport(
                request: request, options: ExportOptions(format: .png))
        }
        while await engine.encodeRequests.count < 2 { await Task.yield() }
        export.cancelBatchExport()
        await engine.releaseEncode()
        let result = try await task.value
        let staged = try XCTUnwrap(result)

        XCTAssertEqual(staged.outcome.itemResults.map(\.state), [.exported, .notStarted])
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: staged.directory.path),
            ["one.png"])
    }

    func testStagedBatchIsRemovedWhenItsCallerGoesAway() async throws {
        let engine = FakeRenderEngine()
        await engine.gateEncodeAfterFirst()
        let root = try emptyRoot()
        let workflow = ExportWorkflowCoordinator(
            export: ExportCoordinator(engine: engine, photosDelivery: nil),
            delivery: AppKitExportDelivery(), destination: Destination(), stagingRoot: root)
        let request = batchRequest()
        let task = Task {
            try await workflow.stageBatchExport(
                request: request, options: ExportOptions(format: .png))
        }
        while await engine.encodeRequests.count < 2 { await Task.yield() }
        task.cancel()
        await engine.releaseEncode()
        let result = try await task.value

        XCTAssertNil(result)
        XCTAssertNil(workflow.stagedBatchExport)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    func testShareDialogModeSwitchesAtMultipleSelection() {
        XCTAssertEqual(ExportWorkflowCoordinator.shareDialogMode(for: 0), .singlePhoto)
        XCTAssertEqual(ExportWorkflowCoordinator.shareDialogMode(for: 1), .singlePhoto)
        XCTAssertEqual(ExportWorkflowCoordinator.shareDialogMode(for: 2), .selectedPhotos)
    }

    func testSinglePhotoCommandsReportMissingImage() async {
        let (workflow, destination) = makeWorkflow()
        workflow.exportDialog()
        await workflow.editInExternalEditor().value
        await workflow.exportOriginalWithSettings().value
        workflow.shareDialog()
        XCTAssertEqual(destination.statuses, Array(repeating: "Open an image first", count: 4))
        XCTAssertNil(workflow.externalEditorHandoffURL)
    }

    func testStagedSingleExportKeepsSnapshotAndLivesUntilDiscard() async throws {
        let engine = FakeRenderEngine()
        let export = ExportCoordinator(engine: engine, photosDelivery: nil)
        let destination = Destination()
        let workflow = ExportWorkflowCoordinator(
            export: export,
            delivery: AppKitExportDelivery(),
            destination: destination
        )
        let assetID = PhotoAssetID(rawValue: "captured-asset")
        var capturedDocument = EditDocument()
        capturedDocument.light.exposure = 1.25
        let captured = ExportSingleRequest(
            assetID: assetID,
            source: ImageSource(
                backing: .data(Data([7])), kind: .standard,
                nativeExtent: CGSize(width: 3, height: 2)
            ),
            document: capturedDocument,
            lut: nil,
            baseName: "Photo",
            revision: 42,
            sourceStem: "Photo"
        )
        destination.exportSingleRequest = photoRequest(
            assetID: PhotoAssetID(rawValue: "later-selection"), data: 9,
            baseName: "Later"
        )
        let options = ExportOptions(
            format: .png, colorSpace: .sRGB, location: .exclude
        )

        let stageResult = await workflow.stageSingleExport(
            request: captured, options: options, fileName: "Photo.png"
        )
        let staged = try XCTUnwrap(stageResult)

        XCTAssertEqual(staged.assetID, assetID)
        XCTAssertEqual(staged.revision, 42)
        XCTAssertEqual(staged.options, options)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.fileURL.path))
        let requests = await engine.encodeRequests
        XCTAssertEqual(requests.last?.assetID, assetID)
        XCTAssertEqual(requests.last?.document, capturedDocument)
        XCTAssertEqual(requests.last?.format, .png)
        XCTAssertEqual(workflow.stagedSingleExport, staged)

        workflow.discardStagedSingleExport()

        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.fileURL.path))
        XCTAssertNil(workflow.stagedSingleExport)
    }

    func testStagedSingleDeliveryRetainsFileForRetryAndConsumesOnlyReportedSuccess() async throws {
        let destination = Destination()
        let workflow = ExportWorkflowCoordinator(
            export: ExportCoordinator(engine: FakeRenderEngine(), photosDelivery: nil),
            delivery: AppKitExportDelivery(),
            destination: destination
        )
        let sourceBytes = Data([4, 8, 15, 16, 23, 42])
        let request = ExportSingleRequest(
            assetID: PhotoAssetID(rawValue: "delivery-retry"),
            source: ImageSource(
                backing: .data(sourceBytes), kind: .standard,
                nativeExtent: CGSize(width: 2, height: 1)),
            document: EditDocument(), lut: nil, baseName: "Delivery")
        let stageResult = await workflow.stageSingleExport(
            request: request, options: ExportOptions(format: .png), fileName: "Delivery.png")
        let staged = try XCTUnwrap(stageResult)

        let refusal = NSError(
            domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError,
            userInfo: [NSLocalizedDescriptionKey: "The destination refused the file"])
        let failure = "Delivery failed: The destination refused the file"
        XCTAssertEqual(
            workflow.finishStagedSingleExport(staged, completed: false, error: refusal), failure)
        // An error is never an acknowledgment, even beside a completed flag.
        XCTAssertEqual(
            workflow.finishStagedSingleExport(staged, completed: true, error: refusal), failure)
        XCTAssertEqual(workflow.stagedSingleExport, staged)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.fileURL.path))
        XCTAssertEqual(destination.statuses.last, failure)
        XCTAssertEqual(
            destination.errors, [],
            "An app-level alert would dismiss the sheet that keeps the file for retry.")

        // Dismissal is a cancellation, so retry sees the same staged output.
        XCTAssertNil(workflow.finishStagedSingleExport(staged, completed: false, error: nil))
        XCTAssertNil(
            workflow.finishStagedSingleExport(
                staged, completed: false, error: CocoaError(.userCancelled)))
        XCTAssertEqual(workflow.stagedSingleExport, staged)
        XCTAssertTrue(FileManager.default.fileExists(atPath: staged.fileURL.path))
        XCTAssertEqual(request.source.backing, .data(sourceBytes))

        XCTAssertNil(workflow.finishStagedSingleExport(staged, completed: true, error: nil))
        XCTAssertNil(workflow.stagedSingleExport)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.fileURL.path))
        XCTAssertEqual(request.source.backing, .data(sourceBytes))

        // A late callback for the consumed export leaves the next one's file alone.
        let nextResult = await workflow.stageSingleExport(
            request: request, options: ExportOptions(format: .png), fileName: "Delivery.png")
        let next = try XCTUnwrap(nextResult)
        XCTAssertNil(workflow.finishStagedSingleExport(staged, completed: true, error: nil))
        XCTAssertEqual(workflow.stagedSingleExport, next)
        XCTAssertTrue(FileManager.default.fileExists(atPath: next.fileURL.path))
        workflow.discardStagedSingleExport()
    }

    func testPhotosDeliveryFailureKeepsStagedFileForRetryAndReceiptConsumesIt() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "KromoraPhotosStagingTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let photos = PhotosDelivery()
        photos.shouldFail = true
        let destination = Destination()
        let workflow = ExportWorkflowCoordinator(
            export: ExportCoordinator(engine: FakeRenderEngine(), photosDelivery: photos),
            delivery: AppKitExportDelivery(),
            destination: destination,
            stagingRoot: root
        )
        let sourceBytes = Data([2, 3, 5, 7])
        let request = ExportSingleRequest(
            assetID: PhotoAssetID(rawValue: "photos-retry"),
            source: ImageSource(
                backing: .data(sourceBytes), kind: .standard,
                nativeExtent: CGSize(width: 2, height: 2)),
            document: EditDocument(), lut: nil, baseName: "Retry")
        let stagedResult = await workflow.stageSingleExport(
            request: request, options: ExportOptions(format: .png), fileName: "Retry.png")
        let staged = try XCTUnwrap(stagedResult)
        let stagedBytes = try Data(contentsOf: staged.fileURL)

        do {
            _ = try await workflow.deliverStagedSingleExportToPhotos(staged)
            XCTFail("expected the injected Photos failure")
        } catch {
            XCTAssertEqual(
                error as? PhotosDeliveryError, .libraryUnavailable("Photos is unavailable"))
        }
        XCTAssertEqual(workflow.stagedSingleExport, staged)
        XCTAssertEqual(try Data(contentsOf: staged.fileURL), stagedBytes)
        XCTAssertEqual(request.source.backing, .data(sourceBytes))

        photos.shouldFail = false
        let receipt = try await workflow.deliverStagedSingleExportToPhotos(staged)
        XCTAssertTrue(receipt.assetAdded)
        XCTAssertEqual(photos.deliveries.count, 2)
        XCTAssertEqual(photos.deliveries[0].0, staged.fileURL)
        XCTAssertEqual(photos.deliveries[0].1, staged.fileName)
        XCTAssertEqual(photos.deliveries[0].2, .png)
        XCTAssertNil(workflow.stagedSingleExport)
        XCTAssertFalse(FileManager.default.fileExists(atPath: staged.fileURL.path))
        XCTAssertEqual(request.source.backing, .data(sourceBytes))
    }

    func testDiscardAndReplacementDuringPhotosDeliveryKeepTheRightFiles() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "KromoraPhotosStagingTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let photos = PhotosDelivery()
        let destination = Destination()
        let workflow = ExportWorkflowCoordinator(
            export: ExportCoordinator(engine: FakeRenderEngine(), photosDelivery: photos),
            delivery: AppKitExportDelivery(),
            destination: destination,
            stagingRoot: root
        )
        let request = ExportSingleRequest(
            assetID: PhotoAssetID(rawValue: "photos-in-flight"),
            source: ImageSource(
                backing: .data(Data([1])), kind: .standard,
                nativeExtent: CGSize(width: 2, height: 2)),
            document: EditDocument(), lut: nil, baseName: "InFlight")

        for shouldFail in [false, true] {
            photos.shouldFail = shouldFail
            let firstResult = await workflow.stageSingleExport(
                request: request, options: ExportOptions(format: .png), fileName: "First.png")
            let first = try XCTUnwrap(firstResult)
            var replacement: StagedSingleExport?
            photos.whileDelivering = {
                workflow.discardStagedSingleExport()
                XCTAssertTrue(
                    FileManager.default.fileExists(atPath: first.fileURL.path),
                    "Photos is still reading the file")
                replacement = await workflow.stageSingleExport(
                    request: request, options: ExportOptions(format: .png),
                    fileName: "Second.png")
            }

            do {
                _ = try await workflow.deliverStagedSingleExportToPhotos(first)
                XCTAssertFalse(shouldFail)
            } catch {
                XCTAssertTrue(shouldFail, "\(error)")
            }

            let second = try XCTUnwrap(replacement)
            XCTAssertFalse(FileManager.default.fileExists(atPath: first.fileURL.path))
            XCTAssertEqual(workflow.stagedSingleExport, second)
            XCTAssertTrue(FileManager.default.fileExists(atPath: second.fileURL.path))
        }
        workflow.discardStagedSingleExport()
    }

    func testFailedStagedSingleExportRemovesPartialFileAndReportsFailure() async {
        let engine = FakeRenderEngine()
        await engine.setFailAfterWritingPartialStagingFile(true)
        let destination = Destination()
        let workflow = ExportWorkflowCoordinator(
            export: ExportCoordinator(engine: engine, photosDelivery: nil),
            delivery: AppKitExportDelivery(),
            destination: destination
        )
        let request = photoRequest(
            assetID: PhotoAssetID(rawValue: "failed-asset"), data: 3, baseName: "Failed"
        )

        let staged = await workflow.stageSingleExport(
            request: request, options: ExportOptions(format: .jpeg), fileName: "Failed.jpg"
        )

        XCTAssertNil(staged)
        XCTAssertNil(workflow.stagedSingleExport)
        XCTAssertEqual(destination.errors.count, 1)
        XCTAssertTrue(destination.errors[0].hasPrefix("Export failed:"))
        let didWritePartial = await engine.didWritePartialStagingFile
        XCTAssertTrue(didWritePartial)
    }

    func testCancelledStagedSingleExportRemovesItsTemporaryDirectory() async throws {
        let engine = FakeRenderEngine()
        await engine.gateNextEncode()
        let stagingRoot = try makeStagingRoot()
        let workflow = ExportWorkflowCoordinator(
            export: ExportCoordinator(engine: engine, photosDelivery: nil),
            delivery: AppKitExportDelivery(),
            stagingRoot: stagingRoot
        )
        let request = photoRequest(
            assetID: PhotoAssetID(rawValue: "cancelled-asset"), data: 4, baseName: "Cancelled"
        )
        let task = Task {
            await workflow.stageSingleExport(
                request: request, options: ExportOptions(format: .png), fileName: "Cancelled.png"
            )
        }
        let deadline = Date().addingTimeInterval(5)
        while await engine.encodeRequests.count == 0 {
            if Date() > deadline {
                XCTFail("encode did not reach its cancellation gate")
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        task.cancel()
        await engine.releaseEncode()

        let result = await task.value
        XCTAssertNil(result)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stagingRoot.path), [])
        XCTAssertNil(workflow.stagedSingleExport)
    }

    func testStagingCancelledAfterTheRenderFinishedLeavesNoStagedFile() async throws {
        let export = ExportCoordinator(engine: FakeRenderEngine(), photosDelivery: nil)
        let stagingRoot = try makeStagingRoot()
        let workflow = ExportWorkflowCoordinator(
            export: export, delivery: AppKitExportDelivery(), stagingRoot: stagingRoot)
        let request = photoRequest(
            assetID: PhotoAssetID(rawValue: "late-cancel"), data: 5, baseName: "Late")
        var task: Task<StagedSingleExport?, Never>?
        // The job leaves the registry after its last cancellation check and before the caller
        // resumes, which is where a dismissed sheet can cancel it.
        export.onActivityChanged = { isActive in
            if !isActive { task?.cancel() }
        }
        task = Task {
            await workflow.stageSingleExport(
                request: request, options: ExportOptions(format: .png), fileName: "Late.png")
        }
        let result = await task?.value

        XCTAssertNil(result ?? nil)
        XCTAssertNil(workflow.stagedSingleExport)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: stagingRoot.path), [])
    }

    func testStagedSingleExportRefusesAnUnresolvedLook() async {
        let engine = FakeRenderEngine()
        let destination = Destination()
        let workflow = ExportWorkflowCoordinator(
            export: ExportCoordinator(engine: engine, photosDelivery: nil),
            delivery: AppKitExportDelivery(),
            destination: destination
        )
        var document = EditDocument()
        document.lut.lutID = LUTID(raw: "/missing/Look.cube")
        let request = ExportSingleRequest(
            assetID: PhotoAssetID(rawValue: "missing-look"),
            source: ImageSource(
                backing: .data(Data([6])), kind: .standard,
                nativeExtent: CGSize(width: 1, height: 1)),
            document: document, lut: nil, baseName: "Photo")

        let staged = await workflow.stageSingleExport(
            request: request, options: ExportOptions(format: .jpeg), fileName: "Photo.jpg")

        XCTAssertNil(staged)
        let encodes = await engine.encodeRequests
        XCTAssertTrue(encodes.isEmpty)
        XCTAssertEqual(
            destination.errors, ["Export failed: the photo's Look could not be loaded"])
    }

    private func makeStagingRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("KromoraStagingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func openPhoto(on destination: Destination, assetID: PhotoAssetID? = nil) {
        destination.exportSingleRequest = ExportSingleRequest(
            assetID: assetID,
            source: ImageSource(
                backing: .data(Data([1])), kind: .standard,
                nativeExtent: CGSize(width: 1, height: 1)),
            document: EditDocument(), lut: nil, baseName: "Photo"
        )
    }

    func testCancelledExternalEditorSheetLeavesNoHandoff() async {
        let sheets = FakeSheets()
        let (workflow, destination) = makeWorkflow(sheets: sheets)
        openPhoto(on: destination)

        await workflow.editInExternalEditor().value

        XCTAssertEqual(sheets.saveCalls, 1)
        XCTAssertEqual(sheets.lastSavePanel?.title, "Edit in External Editor")
        XCTAssertEqual(sheets.lastSavePanel?.nameFieldStringValue, "Photo_external.tiff")
        XCTAssertNil(workflow.externalEditorHandoffURL)
        XCTAssertTrue(destination.statuses.isEmpty)
    }

    func testAcceptedExternalEditorSheetRecordsTheHandoff() async {
        let sheets = FakeSheets()
        sheets.saveURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("KromoraHandoff-\(UUID().uuidString).tiff")
        let (workflow, destination) = makeWorkflow(sheets: sheets)
        openPhoto(on: destination)

        await workflow.editInExternalEditor().value

        XCTAssertEqual(workflow.externalEditorHandoffURL, sheets.saveURL)
    }

    func testDecliningTheMetadataConfirmationSkipsTheFolderSheet() async {
        let sheets = FakeSheets()
        sheets.confirmResult = false
        let (workflow, destination) = makeWorkflow(sheets: sheets)
        openPhoto(on: destination)

        await workflow.exportOriginalWithSettings().value

        XCTAssertEqual(sheets.confirmCalls, 1)
        XCTAssertEqual(sheets.lastConfirmButtons, ["Keep Original Metadata", "Cancel"])
        XCTAssertEqual(sheets.openCalls, 0)
        XCTAssertTrue(destination.statuses.isEmpty)
    }

    func testCancellingTheBundleFolderSheetStartsNoBundle() async {
        let sheets = FakeSheets()
        let (workflow, destination) = makeWorkflow(sheets: sheets)
        openPhoto(on: destination)

        await workflow.exportOriginalWithSettings().value

        XCTAssertEqual(sheets.openCalls, 1)
        XCTAssertEqual(sheets.lastOpenPanel?.prompt, "Export Bundle")
        XCTAssertTrue(destination.statuses.isEmpty)
    }

    func testBundleRenderKeepsAssetIdentitySnapshottedBeforeConfirmation() async throws {
        let sheets = FakeSheets()
        let engine = FakeRenderEngine()
        let export = ExportCoordinator(engine: engine, photosDelivery: nil)
        let destination = Destination()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("KromoraBundleTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        sheets.openURLs = [root]
        let requestedAssetID = PhotoAssetID(rawValue: "requested-asset")
        destination.exportActiveAssetID = requestedAssetID
        destination.exportSourceName = "Photo.png"
        openPhoto(on: destination, assetID: requestedAssetID)
        sheets.confirmHandler = {
            destination.exportActiveAssetID = PhotoAssetID(rawValue: "different-active-asset")
        }
        let workflow = ExportWorkflowCoordinator(
            export: export, delivery: AppKitExportDelivery(sheets: sheets), destination: destination
        )

        await workflow.exportOriginalWithSettings().value

        let requests = await engine.encodeRequests
        XCTAssertEqual(requests.last?.assetID, requestedAssetID)
        XCTAssertTrue(destination.errors.isEmpty)
        XCTAssertTrue(destination.statuses.last?.contains("bundle exported") == true)
        // The streamed companion is recorded in the manifest and verifies against its own bytes.
        let bundle = try OriginalSettingsBundle.verify(
            at: root.appendingPathComponent("Photo.\(OriginalSettingsBundle.fileExtension)", isDirectory: true)
        )
        XCTAssertEqual(bundle.renderedFilename, "Photo_rendered.tif")
    }

    /// A companion that fails after partially writing publishes no bundle through the real command,
    /// reports the failure, and leaves the chosen folder exactly as it was.
    func testFailedBundleCompanionLeavesNoBundleOrPartialFiles() async throws {
        let sheets = FakeSheets()
        let engine = FakeRenderEngine()
        await engine.setFailAfterWritingPartialStagingFile(true)
        let destination = Destination()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("KromoraBundleFailure-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        sheets.openURLs = [root]
        destination.exportSourceName = "Photo.png"
        openPhoto(on: destination)
        let workflow = ExportWorkflowCoordinator(
            export: ExportCoordinator(engine: engine, photosDelivery: nil),
            delivery: AppKitExportDelivery(sheets: sheets),
            destination: destination
        )

        await workflow.exportOriginalWithSettings().value

        let wrotePartial = await engine.didWritePartialStagingFile
        XCTAssertTrue(wrotePartial, "the companion should have started writing before it failed")
        XCTAssertEqual(destination.errors.count, 1)
        XCTAssertTrue(destination.errors.first?.hasPrefix("Bundle export failed") == true)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    // MARK: - Photo changes while a sheet is up

    /// One photo's captured single-photo request.
    private func photoRequest(
        assetID: PhotoAssetID, data: UInt8, document: EditDocument = EditDocument(),
        lut: CubeLUT? = nil, baseName: String
    ) -> ExportSingleRequest {
        let source = ImageSource(
            backing: .data(Data([data])),
            kind: .standard,
            nativeExtent: CGSize(width: 1, height: 1)
        )
        return ExportSingleRequest(
            assetID: assetID, source: source, document: document, lut: lut, baseName: baseName
        )
    }

    /// A subject-masked edit, as Auto produces. Its mask resolves per asset at render time. Stored
    /// once per test: each layer mints its own identity, so a computed value would never compare equal.
    private let maskedDocument: EditDocument = {
        let component = MaskComponent(source: .semantic(SemanticMaskDefinition(target: .subject)))
        let layer = LocalAdjustmentLayer(
            components: [component], adjustments: LocalAdjustments(exposure: 2)
        )
        return EditDocument(localAdjustments: [layer])
    }()

    private func makeLook() throws -> CubeLUT {
        let directory = try makeTemporaryDirectory()
        let text = Fixtures.identityCubeText(size: 2, title: "Held Look")
        let url = try Fixtures.writeCube(text, named: "HeldLook.cube", in: directory)
        return try CubeLUT(url: url)
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("KromoraHeldSheet-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private struct HeldHarness {
        let workflow: ExportWorkflowCoordinator
        let destination: Destination
        let export: ExportCoordinator
        let engine: FakeRenderEngine
        let sheet: HeldSaveSheet
    }

    private func makeHeldHarness() -> HeldHarness {
        let sheet = HeldSaveSheet()
        let engine = FakeRenderEngine()
        let export = ExportCoordinator(engine: engine, photosDelivery: nil)
        let destination = Destination()
        let workflow = ExportWorkflowCoordinator(
            export: export, delivery: AppKitExportDelivery(sheets: sheet), destination: destination
        )
        return HeldHarness(
            workflow: workflow,
            destination: destination,
            export: export,
            engine: engine,
            sheet: sheet
        )
    }

    private func waitUntil(timeout: TimeInterval = 5, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > deadline { return XCTFail("condition not met within \(timeout)s") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    /// Starts Edit in External Editor for `captured`, switches the open photo to another one while
    /// the save sheet is up, accepts the sheet, and returns the request the renderer received.
    private func externalEditorRequest(
        for captured: ExportSingleRequest
    ) async throws -> FakeRenderEngine.Request {
        let directory = try makeTemporaryDirectory()
        let harness = makeHeldHarness()
        harness.destination.exportActiveAssetID = captured.assetID
        harness.destination.exportSingleRequest = captured

        let command = harness.workflow.editInExternalEditor()
        await harness.sheet.waitUntilPresented()
        let other = PhotoAssetID(rawValue: "asset-b")
        harness.destination.exportActiveAssetID = other
        harness.destination.exportSingleRequest = photoRequest(
            assetID: other, data: 2, baseName: "B"
        )
        harness.sheet.resolve(with: directory.appendingPathComponent("A_external.tiff"))
        await command.value
        try await waitUntil { !harness.export.isExporting }

        let requests = await harness.engine.encodeRequests
        return try XCTUnwrap(requests.last)
    }

    func testExternalEditorRendersTheCapturedPhotoWhenTheActivePhotoChanges() async throws {
        let look = try makeLook()
        let captured = photoRequest(
            assetID: PhotoAssetID(rawValue: "asset-a"), data: 1, lut: look, baseName: "A"
        )

        let request = try await externalEditorRequest(for: captured)

        XCTAssertEqual(request.assetID, captured.assetID)
        XCTAssertEqual(request.source, captured.source)
        XCTAssertEqual(request.document, captured.document)
        XCTAssertEqual(request.lutID, look.lutID)
    }

    func testExternalEditorKeepsMaskedDocumentAndIdentityWhenThePhotoChanges() async throws {
        let captured = photoRequest(
            assetID: PhotoAssetID(rawValue: "asset-a"),
            data: 1,
            document: maskedDocument,
            baseName: "A"
        )

        let request = try await externalEditorRequest(for: captured)

        XCTAssertFalse(request.document.isIdentity)
        XCTAssertEqual(request.document, maskedDocument)
        XCTAssertEqual(request.assetID, captured.assetID)
        XCTAssertEqual(request.source, captured.source)
    }

    func testExternalEditorSheetReturningAfterShutdownStartsNoExport() async throws {
        let harness = makeHeldHarness()
        var statuses: [String] = []
        harness.export.onStatus = { statuses.append($0) }
        harness.destination.exportSingleRequest = photoRequest(
            assetID: PhotoAssetID(rawValue: "asset-a"),
            data: 1,
            document: maskedDocument,
            baseName: "A"
        )

        let command = harness.workflow.editInExternalEditor()
        await harness.sheet.waitUntilPresented()
        // Quit runs while the sheet is up. Shutdown would not await a job started afterwards.
        await harness.export.shutdown()
        let late = FileManager.default.temporaryDirectory
            .appendingPathComponent("KromoraLateHandoff-\(UUID().uuidString).tiff")
        harness.sheet.resolve(with: late)
        await command.value

        let encodes = await harness.engine.encodeRequests
        XCTAssertTrue(encodes.isEmpty)
        XCTAssertFalse(harness.export.isExporting)
        XCTAssertNil(harness.workflow.externalEditorHandoffURL)
        XCTAssertEqual(statuses, ["Export is unavailable while Kromora is quitting."])
    }

    func testSelectedExportAndShareRequireSelectionAndUseSelectedRequest() {
        let (workflow, destination) = makeWorkflow()
        workflow.exportDialog()
        destination.exportSelectionCount = 3
        workflow.shareDialog()
        XCTAssertEqual(destination.selectedOnlyCalls, [true, true])
        XCTAssertEqual(destination.statuses, [
            "Open an image first", "Select at least one photo to share",
        ])
    }

    func testUnrelatedCompletionAndFailureLeaveNoHandoffState() {
        let (workflow, _) = makeWorkflow()
        workflow.exportCompleted(at: URL(fileURLWithPath: "/tmp/unrelated.tiff"))
        workflow.exportFailed()
        XCTAssertNil(workflow.externalEditorHandoffURL)
    }

    private func makeShareRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("KromoraShareTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    func testShareOptionsAreMessageSizedHEICNeverTIFFOrFullSize() {
        for format in [ShareExportPolicy.preferredFormat, ShareExportPolicy.fallbackFormat] {
            let options = ShareExportPolicy.options(format: format)
            XCTAssertNotEqual(options.format, .tiff)
            XCTAssertEqual(options.sizing, .longEdge(4096))
            XCTAssertEqual(options.quality, 0.85)
            XCTAssertEqual(options.colorSpace, .current)
            XCTAssertNoThrow(try options.validate())
        }
        XCTAssertEqual(ShareExportPolicy.preferredFormat, .heif)
        XCTAssertEqual(ShareExportPolicy.fallbackFormat, .jpeg)
        XCTAssertTrue(
            ShareExportPolicy.preferredFormat.utType.conforms(to: ShareExportPolicy.providerContentType)
        )
        XCTAssertTrue(
            ShareExportPolicy.fallbackFormat.utType.conforms(to: ShareExportPolicy.providerContentType)
        )
    }

    func testShareRendersLazilyIntoItsDirectoryAndRemovalLeavesNothing() async throws {
        let root = try makeShareRoot()
        let (workflow, destination) = makeWorkflow(shareRoot: root)
        openPhoto(on: destination)
        let request = try XCTUnwrap(destination.exportSingleRequest)
        let directory = root.appendingPathComponent("render", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let url = try await workflow.renderShareFile(request, assetID: nil, into: directory)

        XCTAssertNotEqual(url.pathExtension.lowercased(), "tif")
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        try FileManager.default.removeItem(at: directory)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testCancelledShareRenderDoesNotWriteEncodedData() async throws {
        let (workflow, _) = makeWorkflow()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("KromoraShareCancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let render = Task {
            try await workflow.renderShareFile(name: "Photo", into: directory) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return Data("encoded bytes".utf8)
            }
        }
        do {
            _ = try await render.value
            XCTFail("cancelled Share render must not create a file")
        } catch is CancellationError {
        }

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), [])
    }

    func testStartingShareCleansAbandonedFilesWithoutTouchingUserExports() throws {
        try XCTSkipIf(NSApplication.shared.keyWindow != nil, "A key window is present")
        let root = try makeShareRoot()
        let userFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("user-export-\(UUID().uuidString).tiff")
        try Data([1]).write(to: userFile)
        addTeardownBlock { try? FileManager.default.removeItem(at: userFile) }
        let stale = root.appendingPathComponent("abandoned", isDirectory: true)
        try FileManager.default.createDirectory(at: stale, withIntermediateDirectories: true)
        try Data([1]).write(to: stale.appendingPathComponent("a.tiff"))

        let (workflow, destination) = makeWorkflow(shareRoot: root)
        openPhoto(on: destination)
        workflow.shareDialog()

        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: userFile.path))
    }

    func testShareWithoutWindowRemovesTemporaryDirectoryAndReportsStatus() throws {
        try XCTSkipIf(NSApplication.shared.keyWindow != nil, "A key window is present")
        let root = try makeShareRoot()
        let (workflow, destination) = makeWorkflow(shareRoot: root)
        openPhoto(on: destination)

        workflow.shareDialog()

        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        XCTAssertEqual(destination.statuses.last, "Share unavailable: no window to present the sharing menu")
    }

    private func makeMultiShare(
        engine: FakeRenderEngine, root: URL, export: ExportCoordinator? = nil
    ) -> (ExportWorkflowCoordinator, Destination, NSWindow) {
        let destination = Destination()
        let workflow = ExportWorkflowCoordinator(
            export: export ?? ExportCoordinator(engine: engine, photosDelivery: nil),
            delivery: AppKitExportDelivery(sheets: FakeSheets()), destination: destination,
            shareRoot: root
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [.titled], backing: .buffered, defer: true
        )
        let anchor = NSView(frame: NSRect(x: 0, y: 0, width: 40, height: 20))
        window.contentView?.addSubview(anchor)
        workflow.macDelivery.shareAnchorView = anchor
        destination.exportSelectionCount = 2
        destination.batch = ExportBatchRequest(
            items: [
                ExportCoordinator.BatchItem(url: nil, data: Data([1]), name: "A.dng"),
                ExportCoordinator.BatchItem(url: nil, data: Data([2]), name: "A.cr3"),
            ],
            document: EditDocument(), lut: nil
        )
        return (workflow, destination, window)
    }

    private func loadFile(_ provider: NSItemProvider) async throws -> Data {
        let type = ShareExportPolicy.providerContentType.identifier
        return try await withCheckedThrowingContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                guard let url else {
                    continuation.resume(throwing: error ?? CocoaError(.fileReadUnknown))
                    return
                }
                // The loaded copy is deleted when the callback returns, so read it here.
                continuation.resume(with: Result { try Data(contentsOf: url) })
            }
        }
    }

    private func shareFileExtensions(in root: URL) throws -> [String] {
        let fileManager = FileManager.default
        let directories = try fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        return try directories.flatMap { directory in
            try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .map(\.pathExtension)
        }.sorted()
    }

    func testMultiPhotoSharePresentsPickerBeforeAnyRenderAndCleansUpAfterSuccess() async throws {
        let root = try makeShareRoot()
        let engine = FakeRenderEngine()
        let (workflow, destination, window) = makeMultiShare(engine: engine, root: root)
        var items: [Any] = []
        var anchor: NSView?
        var placementRect: NSRect?
        var shown: NSSharingServicePicker?
        var rendersAtPresentation = -1
        workflow.macDelivery.showPicker = { pickerItems, picker, placement in
            items = pickerItems
            anchor = placement.view
            placementRect = placement.rect
            shown = picker
        }
        workflow.shareDialog()
        rendersAtPresentation = await engine.encodeRequests.count

        XCTAssertEqual(rendersAtPresentation, 0)
        XCTAssertTrue(anchor === workflow.macDelivery.shareAnchorView)
        XCTAssertEqual(placementRect, NSRect(x: 0, y: 0, width: 40, height: 20))
        XCTAssertEqual(items.count, 2)
        let providers = try XCTUnwrap(items as? [NSItemProvider])
        XCTAssertEqual(providers.map(\.suggestedName), ["A", "A 2"])
        XCTAssertTrue(providers.allSatisfy { provider in
            provider.registeredTypeIdentifiers.contains(
                ShareExportPolicy.providerContentType.identifier
            )
        })

        for provider in providers {
            _ = try await loadFile(provider)
        }
        XCTAssertEqual(try shareFileExtensions(in: root), ["heic", "heic"])
        let requests = await engine.encodeRequests
        XCTAssertEqual(requests.count, 2)
        XCTAssertTrue(requests.allSatisfy { $0.format == .heif })

        // Finishing the share removes the directory.
        let service = NSSharingService(
            title: "T", image: NSImage(size: NSSize(width: 1, height: 1)),
            alternateImage: nil, handler: {}
        )
        XCTAssertNotEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).count, 0)
        let delegate = try XCTUnwrap(shown?.delegate as? SharePickerDelegate)
        delegate.sharingService(service, didShareItems: [])
        withExtendedLifetime((window, destination)) {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }

    func testCopyServiceWritesDecodableJPEGImagesAndSurvivesCleanup() async throws {
        let root = try makeShareRoot()
        let engine = FakeRenderEngine()
        let (workflow, destination, window) = makeMultiShare(engine: engine, root: root)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("kromora-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        workflow.macDelivery.sharePasteboard = pasteboard
        var shown: NSSharingServicePicker?
        workflow.macDelivery.showPicker = { _, picker, _ in shown = picker }
        workflow.shareDialog()

        let picker = try XCTUnwrap(shown)
        let delegate = try XCTUnwrap(picker.delegate as? SharePickerDelegate)
        let system = NSSharingService(
            title: ShareCopyPolicy.serviceTitle, image: NSImage(size: NSSize(width: 1, height: 1)),
            alternateImage: nil, handler: {}
        )
        let services = delegate.sharingServicePicker(
            picker, sharingServicesForItems: [], proposedSharingServices: [system]
        )
        XCTAssertEqual(services.count, 1)
        XCTAssertFalse(services[0] === system, "the system Copy must be replaced")

        let request = ShareCopyPolicy.options
        XCTAssertEqual(request.format, .jpeg)
        XCTAssertEqual(request.sizing, ShareExportPolicy.options().sizing)

        services[0].perform(withItems: [])
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: root.path) == false {
            try await Task.sleep(for: .milliseconds(10))
        }

        // Cleanup removed the temporary directory, yet the clipboard still holds the images.
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        let items = try XCTUnwrap(pasteboard.pasteboardItems)
        XCTAssertEqual(items.count, 2)
        for item in items {
            XCTAssertEqual(item.types, [ShareCopyPolicy.pasteboardType])
            XCTAssertNotNil(item.data(forType: ShareCopyPolicy.pasteboardType))
        }
        let requests = await engine.encodeRequests
        XCTAssertEqual(requests.count, 2)
        XCTAssertTrue(requests.allSatisfy { $0.format == .jpeg })
        withExtendedLifetime((window, destination)) {}
    }

    func testLocalizedSystemCopyIsReplacedByASingleJPEGCopy() async throws {
        let root = try makeShareRoot()
        let engine = FakeRenderEngine()
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 3, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let jpeg = try XCTUnwrap(bitmap.representation(using: .jpeg, properties: [:]))
        await engine.setEncodedData(jpeg, for: .jpeg)
        let (workflow, destination, window) = makeMultiShare(engine: engine, root: root)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("kromora-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        workflow.macDelivery.sharePasteboard = pasteboard
        workflow.macDelivery.nativeCopyTitles = ["Copier"]
        var shown: NSSharingServicePicker?
        workflow.macDelivery.showPicker = { _, picker, _ in shown = picker }
        workflow.shareDialog()

        let picker = try XCTUnwrap(shown)
        let delegate = try XCTUnwrap(picker.delegate as? SharePickerDelegate)
        let system = NSSharingService(
            title: "Copier", image: NSImage(size: NSSize(width: 1, height: 1)),
            alternateImage: nil, handler: {}
        )
        let other = NSSharingService(
            title: "Mail", image: NSImage(size: NSSize(width: 1, height: 1)),
            alternateImage: nil, handler: {}
        )
        let services = delegate.sharingServicePicker(
            picker, sharingServicesForItems: [], proposedSharingServices: [system, other]
        )
        XCTAssertEqual(services.count, 2)
        XCTAssertFalse(services[0] === system, "the system Copy must be replaced")
        XCTAssertEqual(services[0].title, "Copier")
        XCTAssertTrue(services[1] === other, "other proposed services must be preserved")
        XCTAssertEqual(services.filter { $0.title == "Copier" }.count, 1)

        let request = ShareCopyPolicy.options
        XCTAssertEqual(request.format, .jpeg)
        XCTAssertEqual(request.sizing, ShareExportPolicy.options().sizing)

        services[0].perform(withItems: [])
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: root.path) == false {
            try await Task.sleep(for: .milliseconds(10))
        }

        // Cleanup removed the temporary directory, yet the clipboard still holds the images.
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        let items = try XCTUnwrap(pasteboard.pasteboardItems)
        XCTAssertEqual(items.count, 2)
        for item in items {
            XCTAssertEqual(item.types, [ShareCopyPolicy.pasteboardType])
            let data = try XCTUnwrap(item.data(forType: ShareCopyPolicy.pasteboardType))
            let decoded = try XCTUnwrap(NSBitmapImageRep(data: data))
            XCTAssertEqual(decoded.pixelsWide, 4)
            XCTAssertEqual(decoded.pixelsHigh, 3)
        }
        let requests = await engine.encodeRequests
        XCTAssertEqual(requests.count, 2)
        XCTAssertTrue(requests.allSatisfy { $0.format == .jpeg })
        withExtendedLifetime((window, destination)) {}
    }

    func testCopyStopsRenderingAndLeavesClipboardUntouchedPastByteLimit() async throws {
        let root = try makeShareRoot()
        let (workflow, destination, window) = makeMultiShare(engine: FakeRenderEngine(), root: root)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("kromora-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        workflow.macDelivery.sharePasteboard = pasteboard
        pasteboard.clearContents()
        pasteboard.setString("previous", forType: .string)

        var encoded = 0
        let items = (0..<5).map { _ in
            ShareCopyItem { _ in
                encoded += 1
                return Data(count: 100)
            }
        }

        await workflow.copyToPasteboard(items, byteLimit: 250)

        XCTAssertEqual(encoded, 3, "rendering stops at the first image that crosses the limit")
        XCTAssertEqual(pasteboard.string(forType: .string), "previous")
        XCTAssertNil(pasteboard.pasteboardItems?.first?.data(forType: ShareCopyPolicy.pasteboardType))

        encoded = 0
        await workflow.copyToPasteboard(Array(items.prefix(2)), byteLimit: 250)
        XCTAssertEqual(encoded, 2)
        XCTAssertEqual(pasteboard.pasteboardItems?.count, 2)
        withExtendedLifetime((window, destination)) {}
    }

    func testPasteboardWriterAdvertisesImageTypeWithDecodableBytes() throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("kromora-test-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 3, bitsPerSample: 8,
            samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let jpeg = try XCTUnwrap(rep.representation(using: .jpeg, properties: [:]))

        XCTAssertTrue(SharePasteboardWriter.write([jpeg], to: pasteboard))
        XCTAssertFalse(SharePasteboardWriter.write([], to: pasteboard) )
        let data = try XCTUnwrap(pasteboard.pasteboardItems?.first?.data(forType: ShareCopyPolicy.pasteboardType))
        let decoded = try XCTUnwrap(NSBitmapImageRep(data: data))
        XCTAssertEqual(decoded.pixelsWide, 4)
        XCTAssertEqual(decoded.pixelsHigh, 3)
        XCTAssertNil(pasteboard.string(forType: .fileURL))
    }

    func testMultiPhotoShareDisambiguatesCaseInsensitiveFilenameCollisions() async throws {
        let root = try makeShareRoot()
        let engine = FakeRenderEngine()
        let (workflow, destination, window) = makeMultiShare(engine: engine, root: root)
        destination.batch = ExportBatchRequest(
            items: [
                ExportCoordinator.BatchItem(url: nil, data: Data([1]), name: "Photo.dng"),
                ExportCoordinator.BatchItem(url: nil, data: Data([2]), name: "photo.cr3"),
            ],
            document: EditDocument(), lut: nil
        )
        var items: [Any] = []
        workflow.macDelivery.showPicker = { pickerItems, _, _ in items = pickerItems }

        workflow.shareDialog()

        let providers = try XCTUnwrap(items as? [NSItemProvider])
        XCTAssertEqual(providers.map(\.suggestedName), ["Photo", "photo 2"])
        for provider in providers {
            _ = try await loadFile(provider)
        }
        XCTAssertEqual(try shareFileExtensions(in: root), ["heic", "heic"])
        withExtendedLifetime((window, destination)) {}
    }

    func testMultiPhotoShareRetriesJPEGWhenHEIFFailsWithoutDroppingItems() async throws {
        let root = try makeShareRoot()
        let engine = FakeRenderEngine()
        await engine.setFailingEncodeFormats([.heif])
        let (workflow, destination, window) = makeMultiShare(engine: engine, root: root)
        var items: [Any] = []
        workflow.macDelivery.showPicker = { pickerItems, _, _ in items = pickerItems }
        workflow.shareDialog()

        let providers = try XCTUnwrap(items as? [NSItemProvider])
        XCTAssertEqual(providers.count, 2)
        for provider in providers {
            // The provider has a generic image type because the concrete format is chosen lazily.
            let data = try await loadFile(provider)
            XCTAssertEqual(data, Data("fake-\(ExportFormat.jpeg.rawValue)".utf8))
        }
        XCTAssertEqual(try shareFileExtensions(in: root), ["jpg", "jpg"])
        let formats = await engine.encodeRequests.map(\.format)
        XCTAssertEqual(formats, [.heif, .jpeg, .heif, .jpeg])
        withExtendedLifetime((window, destination)) {}
    }

    /// Quit while one lazy representation is parked in the encoder. Representations requested while
    /// that job drains, and after shutdown returns, start no render, write no file, and each fail once.
    /// Quit then removes the Share directory the workflow owned.
    func testShareRepresentationsRequestedDuringAndAfterQuitStartNoRender() async throws {
        let root = try makeShareRoot()
        let engine = FakeRenderEngine()
        let export = ExportCoordinator(engine: engine, photosDelivery: nil)
        // The workflow holds its destination weakly, so the test keeps it and the window alive.
        let (workflow, destination, window) = makeMultiShare(engine: engine, root: root, export: export)
        var items: [Any] = []
        workflow.macDelivery.showPicker = { pickerItems, _, _ in items = pickerItems }
        workflow.shareDialog()
        let providers = try XCTUnwrap(items as? [NSItemProvider])
        XCTAssertEqual(providers.count, 2)
        guard providers.count == 2 else { return }

        await engine.gateNextEncode()
        let parked = Task { try await loadFile(providers[0]) }
        try await waitUntilEncodeIsHeld(engine)

        let drain = Task { await export.shutdown() }
        try await waitUntil { export.isShuttingDown }
        await assertRepresentationFails(providers[1])

        await engine.releaseEncode()
        await drain.value
        if case .success = await parked.result {
            XCTFail("the parked representation should settle as cancelled")
        }
        await assertRepresentationFails(providers[1])

        let renders = await engine.encodeRequests.count
        XCTAssertEqual(renders, 1, "only the parked representation rendered")
        XCTAssertEqual(try shareFileExtensions(in: root), [], "no representation wrote a file")

        workflow.shutdown()
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        withExtendedLifetime((window, destination)) {}
    }

    /// Loads one lazy representation and asserts it failed, which is its one terminal result.
    private func assertRepresentationFails(_ provider: NSItemProvider) async {
        do {
            _ = try await loadFile(provider)
            XCTFail("a representation requested after quit must not render")
        } catch {
        }
    }

    /// Waits until the engine has begun an encode and is holding it.
    private func waitUntilEncodeIsHeld(_ engine: FakeRenderEngine) async throws {
        let deadline = Date().addingTimeInterval(5)
        while await engine.activeEncodes == 0 {
            if Date() > deadline { return XCTFail("the encode never started") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testMultiPhotoShareCancellationRemovesTheShareDirectory() throws {
        let root = try makeShareRoot()
        let (workflow, destination, window) = makeMultiShare(engine: FakeRenderEngine(), root: root)
        var shown: NSSharingServicePicker?
        workflow.macDelivery.showPicker = { _, picker, _ in shown = picker }
        workflow.shareDialog()
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path))

        let picker = try XCTUnwrap(shown)
        (picker.delegate as? SharePickerDelegate)?.sharingServicePicker(picker, didChoose: nil)

        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        withExtendedLifetime((window, destination)) {}
    }

    func testMultiPhotoShareFailureRemovesTheShareDirectory() async throws {
        let root = try makeShareRoot()
        let engine = FakeRenderEngine()
        await engine.setShouldFailEncode(true)
        let (workflow, destination, window) = makeMultiShare(engine: engine, root: root)
        var items: [Any] = []
        var shown: NSSharingServicePicker?
        workflow.macDelivery.showPicker = { pickerItems, picker, _ in
            items = pickerItems
            shown = picker
        }
        workflow.shareDialog()
        let provider = try XCTUnwrap((items as? [NSItemProvider])?.first)

        do {
            _ = try await loadFile(provider)
            XCTFail("Both encodes fail, so loading must fail")
        } catch {}
        let service = NSSharingService(
            title: "T", image: NSImage(size: NSSize(width: 1, height: 1)),
            alternateImage: nil, handler: {}
        )
        let delegate = try XCTUnwrap(shown?.delegate as? SharePickerDelegate)
        delegate.sharingService(service, didFailToShareItems: items, error: CocoaError(.fileReadUnknown))

        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
        withExtendedLifetime((window, destination)) {}
    }

    func testShareWithoutAnchorFallsBackToTheKeyWindow() throws {
        let root = try makeShareRoot()
        let (workflow, destination, window) = makeMultiShare(engine: FakeRenderEngine(), root: root)
        workflow.macDelivery.shareAnchorView = nil
        var presentedIn: NSView?
        workflow.macDelivery.showPicker = { _, _, placement in presentedIn = placement.view }
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        try XCTSkipIf(NSApplication.shared.keyWindow !== window, "Window did not become key")

        workflow.shareDialog()

        XCTAssertTrue(presentedIn === window.contentView)
        XCTAssertNotEqual(destination.statuses.last, "Share unavailable: no window to present the sharing menu")
    }

    func testZeroSizeAnchorFallsBackToTheKeyWindowRatherThanAnchoringAtTheEdge() throws {
        let root = try makeShareRoot()
        let (workflow, _, window) = makeMultiShare(engine: FakeRenderEngine(), root: root)
        let anchor = try XCTUnwrap(workflow.macDelivery.shareAnchorView)
        XCTAssertNotNil(SharePickerPlacement(anchor: anchor))
        anchor.frame = .zero
        XCTAssertNil(SharePickerPlacement(anchor: anchor))
        var placement: SharePickerPlacement?
        workflow.macDelivery.showPicker = { _, _, value in placement = value }
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        try XCTSkipIf(NSApplication.shared.keyWindow !== window, "Window did not become key")

        workflow.shareDialog()

        XCTAssertTrue(placement?.view === window.contentView)
    }

    func testDetachedAnchorFallsBackToTheKeyWindow() throws {
        let root = try makeShareRoot()
        let (workflow, _, window) = makeMultiShare(engine: FakeRenderEngine(), root: root)
        let anchor = try XCTUnwrap(workflow.macDelivery.shareAnchorView)
        anchor.removeFromSuperview()
        var presentedIn: NSView?
        workflow.macDelivery.showPicker = { _, _, placement in presentedIn = placement.view }
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        try XCTSkipIf(NSApplication.shared.keyWindow !== window, "Window did not become key")

        workflow.shareDialog()

        XCTAssertTrue(presentedIn === window.contentView)
    }

    func testShareAnchorTracksItsHostMovingBetweenWindows() throws {
        let root = try makeShareRoot()
        let (workflow, destination) = makeWorkflow(shareRoot: root)
        destination.exportSelectionCount = 1
        openPhoto(on: destination)
        let host = NSHostingView(rootView: ShareAnchorView(delivery: workflow.macDelivery))
        host.frame = NSRect(x: 0, y: 0, width: 40, height: 20)
        host.layoutSubtreeIfNeeded()

        let firstWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [], backing: .buffered, defer: true
        )
        firstWindow.isReleasedWhenClosed = false
        defer {
            host.removeFromSuperview()
            firstWindow.close()
        }
        firstWindow.contentView?.addSubview(host)
        firstWindow.contentView?.layoutSubtreeIfNeeded()
        host.layoutSubtreeIfNeeded()
        drainMainActor()

        let firstAnchor = try XCTUnwrap(workflow.macDelivery.shareAnchorView)
        XCTAssertTrue(firstAnchor.window === firstWindow)

        host.removeFromSuperview()
        XCTAssertNil(workflow.macDelivery.shareAnchorView)

        let secondWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
            styleMask: [], backing: .buffered, defer: true
        )
        secondWindow.isReleasedWhenClosed = false
        defer { secondWindow.close() }
        secondWindow.contentView?.addSubview(host)
        secondWindow.contentView?.layoutSubtreeIfNeeded()
        host.layoutSubtreeIfNeeded()
        drainMainActor()

        let secondAnchor = try XCTUnwrap(workflow.macDelivery.shareAnchorView)
        XCTAssertTrue(secondAnchor.window === secondWindow)
        XCTAssertTrue(firstAnchor === secondAnchor)

        var presentedItems: [Any] = []
        var presentedIn: NSView?
        workflow.macDelivery.showPicker = { items, _, placement in
            presentedItems = items
            presentedIn = placement.view
        }
        workflow.shareDialog()
        XCTAssertTrue(presentedIn === secondAnchor)
        XCTAssertEqual(presentedItems.count, 1)

        destination.exportSelectionCount = 2
        destination.batch = ExportBatchRequest(
            items: [
                ExportCoordinator.BatchItem(url: nil, data: Data([1]), name: "A.dng"),
                ExportCoordinator.BatchItem(url: nil, data: Data([2]), name: "B.dng"),
            ],
            document: EditDocument(), lut: nil
        )
        workflow.shareDialog()
        XCTAssertTrue(presentedIn === secondAnchor)
        XCTAssertEqual(presentedItems.count, 2)

        host.removeFromSuperview()
        XCTAssertNil(workflow.macDelivery.shareAnchorView)
        firstWindow.close()
        secondWindow.close()
    }

    func testPickerDismissalAndShareServiceTerminalCallbacksReleaseTheirExports() {
        let picker = NSSharingServicePicker(items: [])
        var dismissalFinished = false
        let dismissalDelegate = SharePickerDelegate { dismissalFinished = true }
        dismissalDelegate.sharingServicePicker(picker, didChoose: nil)
        XCTAssertTrue(dismissalFinished)

        let service = NSSharingService(
            title: "Test",
            image: NSImage(size: NSSize(width: 1, height: 1)),
            alternateImage: nil,
            handler: {}
        )
        var shared = false
        let completionDelegate = SharePickerDelegate { shared = true }
        completionDelegate.sharingService(service, didShareItems: [])
        XCTAssertTrue(shared)

        var failed = false
        let failureDelegate = SharePickerDelegate { failed = true }
        failureDelegate.sharingService(service, didFailToShareItems: [], error: CocoaError(.fileReadUnknown))
        XCTAssertTrue(failed)
    }

    // MARK: - Share finishes (review prompt signal)

    private var editedDocument: EditDocument {
        var document = EditDocument()
        document.light.exposure = 0.5
        return document
    }

    /// A two-photo share whose items carry the given documents, with the finish count observed.
    private func makeCountedShare(
        documents: [EditDocument?], engine: FakeRenderEngine = FakeRenderEngine()
    ) throws -> (workflow: ExportWorkflowCoordinator, providers: [NSItemProvider], picker: () -> NSSharingServicePicker?, finishes: () -> Int, starts: () -> Int, window: NSWindow) {
        let root = try makeShareRoot()
        let (workflow, destination, window) = makeMultiShare(engine: engine, root: root)
        destination.batch = ExportBatchRequest(
            items: documents.enumerated().map { index, document in
                ExportCoordinator.BatchItem(
                    url: nil, data: Data([UInt8(index + 1)]), name: "P\(index).dng", document: document)
            },
            document: EditDocument(), lut: nil
        )
        var finishes = 0
        var starts = 0
        workflow.onShareFinished = { finishes += 1 }
        workflow.onShareSessionStarted = { starts += 1 }
        var items: [Any] = []
        var shown: NSSharingServicePicker?
        workflow.macDelivery.showPicker = { pickerItems, picker, _ in
            items = pickerItems
            shown = picker
        }
        workflow.shareDialog()
        let providers = try XCTUnwrap(items as? [NSItemProvider])
        return (workflow, providers, { shown }, { finishes }, { starts }, window)
    }

    func testEditedShareCountsOncePerSessionAcrossRepresentations() async throws {
        let share = try makeCountedShare(documents: [editedDocument, editedDocument])
        XCTAssertEqual(share.starts(), 1)
        XCTAssertEqual(share.finishes(), 0, "opening the picker does not count")
        for provider in share.providers { _ = try await loadFile(provider) }
        _ = try await loadFile(share.providers[0])
        XCTAssertEqual(share.finishes(), 1)
        XCTAssertTrue(share.workflow.hasActiveShareSession)
        withExtendedLifetime(share.window) {}
    }

    func testIdentityShareDoesNotCountButLaterEditedRepresentationDoes() async throws {
        let share = try makeCountedShare(documents: [EditDocument(), editedDocument])
        _ = try await loadFile(share.providers[0])
        XCTAssertEqual(share.finishes(), 0)
        _ = try await loadFile(share.providers[1])
        XCTAssertEqual(share.finishes(), 1)
        withExtendedLifetime(share.window) {}
    }

    func testFailedRenderDoesNotCountShare() async throws {
        let engine = FakeRenderEngine()
        await engine.setShouldFailEncode(true)
        let share = try makeCountedShare(documents: [editedDocument, editedDocument], engine: engine)
        do {
            _ = try await loadFile(share.providers[0])
            XCTFail("render should fail")
        } catch {}
        XCTAssertEqual(share.finishes(), 0)
        withExtendedLifetime(share.window) {}
    }

    func testDismissingPickerBeforeAnyRequestDoesNotCountShare() throws {
        let share = try makeCountedShare(documents: [editedDocument, editedDocument])
        let picker = try XCTUnwrap(share.picker())
        let delegate = try XCTUnwrap(picker.delegate as? SharePickerDelegate)
        delegate.sharingServicePicker(picker, didChoose: nil)
        XCTAssertEqual(share.finishes(), 0)
        XCTAssertFalse(share.workflow.hasActiveShareSession)
        withExtendedLifetime(share.window) {}
    }
}

/// A save sheet that stays up until the test answers it, so the open photo can change while the
/// command is suspended. Other panels answer as `FakeSheets` does.
@MainActor
private final class HeldSaveSheet: AppKitPanelPresenting {
    private(set) var isPresented = false
    private var presentedWaiters: [CheckedContinuation<Void, Never>] = []
    private var answer: CheckedContinuation<URL?, Never>?
    private let others = FakeSheets()

    func chooseSaveURL(configure: (NSSavePanel) -> Void) async -> URL? {
        configure(NSSavePanel())
        isPresented = true
        for waiter in presentedWaiters { waiter.resume() }
        presentedWaiters.removeAll()
        return await withCheckedContinuation { answer = $0 }
    }

    func waitUntilPresented() async {
        if isPresented { return }
        await withCheckedContinuation { presentedWaiters.append($0) }
    }

    /// Dismisses the sheet with `url`, or cancels it with `nil`.
    func resolve(with url: URL?) {
        answer?.resume(returning: url)
        answer = nil
    }

    func chooseOpenURLs(configure: (NSOpenPanel) -> Void) async -> [URL]? {
        await others.chooseOpenURLs(configure: configure)
    }

    func confirmExportSetup(title: String, message: String, accessory: NSView) async -> Bool {
        await others.confirmExportSetup(title: title, message: message, accessory: accessory)
    }

    func confirm(
        message: String, informativeText: String, style: ConfirmationStyle, buttons: [String]
    ) async -> Bool {
        await others.confirm(
            message: message,
            informativeText: informativeText,
            style: style,
            buttons: buttons
        )
    }
}
