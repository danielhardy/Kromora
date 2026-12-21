import AppKit
import UniformTypeIdentifiers
import XCTest

@testable import KromoraKit

/// KRMA-1260: a Library drag is one lazily rendered, full-size JPEG per dragged photo.
@MainActor
final class LibraryPhotoPromiseTests: TempDirectoryTestCase {
    private func makeWorkflow(engine: FakeRenderEngine) -> (
        ExportWorkflowCoordinator, ExportCoordinator
    ) {
        let export = ExportCoordinator(engine: engine, photosDelivery: nil)
        let delivery = AppKitExportDelivery(sheets: FakeSheets())
        return (ExportWorkflowCoordinator(export: export, delivery: delivery), export)
    }

    private func makeRequest(names: [String]) -> ExportBatchRequest {
        ExportBatchRequest(
            items: names.enumerated().map { index, name in
                ExportCoordinator.BatchItem(url: nil, data: Data([UInt8(index + 1)]), name: name)
            },
            document: EditDocument(),
            lut: nil
        )
    }

    /// The delegate is retained through `userInfo`, because the provider holds its delegate weakly.
    private func delegate(_ provider: NSFilePromiseProvider) throws -> LibraryPhotoPromiseDelegate {
        try XCTUnwrap(provider.userInfo as? LibraryPhotoPromiseDelegate)
    }

    /// Plays the destination's part: asks for the file at `url`. The returned task finishes when the
    /// promise does, so a test can ask for several files before waiting on any of them.
    private func startWrite(_ provider: NSFilePromiseProvider, to url: URL) throws -> Task<
        Void, Error
    > {
        let delegate = try delegate(provider)
        return Task { @MainActor in
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, Error>) in
                delegate.filePromiseProvider(provider, writePromiseTo: url) { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
            }
        }
    }

    private func writePromise(_ provider: NSFilePromiseProvider, to url: URL) async throws {
        try await startWrite(provider, to: url).value
    }

    private func fileName(of provider: NSFilePromiseProvider) throws -> String {
        try delegate(provider).filePromiseProvider(
            provider, fileNameForType: UTType.jpeg.identifier)
    }

    // MARK: Options

    func testDragOptionsAreFullSizeJPEGMatchingExportDefaults() throws {
        let options = LibraryDragExportPolicy.options

        XCTAssertEqual(options, ExportOptions.default)
        XCTAssertEqual(options.format, .jpeg)
        XCTAssertEqual(options.sizing, .fullSize)
        XCTAssertEqual(options.quality, 0.95)
        XCTAssertEqual(options.colorSpace, .current)
        XCTAssertEqual(options.metadata, .preserve)
        XCTAssertEqual(options.location, .exclude)
        XCTAssertNoThrow(try options.validate())
        XCTAssertEqual(LibraryDragExportPolicy.fileExtension, "jpg")
        XCTAssertEqual(LibraryDragExportPolicy.fileType, UTType.jpeg.identifier)
    }

    // MARK: Lazy rendering

    func testPromisesRenderNothingUntilTheDestinationRequestsAFile() async throws {
        let engine = FakeRenderEngine()
        let (workflow, _) = makeWorkflow(engine: engine)

        let providers = workflow.macDelivery.libraryDragProviders(
            for: workflow.libraryDragFiles(for: makeRequest(names: ["DSC001.ARW"])))

        XCTAssertEqual(providers.count, 1)
        let renderedBeforeDrop = await engine.renderRequests.count
        XCTAssertEqual(renderedBeforeDrop, 0, "creating the drag must not encode anything")

        let url = tempDirectory.appendingPathComponent("DSC001.jpg")
        try await writePromise(providers[0], to: url)

        let requests = await engine.renderRequests
        XCTAssertEqual(requests.count, 1)
        let request = try XCTUnwrap(requests.first)
        XCTAssertEqual(request.exportOptions, LibraryDragExportPolicy.options)
        guard case .encoded(let format, _) = request.output else {
            return XCTFail("a dragged photo is encoded, not a raster preview")
        }
        XCTAssertEqual(format, .jpeg)
        XCTAssertEqual(try Data(contentsOf: url), Data("fake-JPEG".utf8))
    }

    func testRefusedDragWritesNothingAndFailsWhileAnotherJobRuns() async throws {
        let engine = FakeRenderEngine()
        let (workflow, export) = makeWorkflow(engine: engine)
        let providers = workflow.macDelivery.libraryDragProviders(
            for: workflow.libraryDragFiles(for: makeRequest(names: ["DSC001.ARW"])))
        let busy = try XCTUnwrap(export.admitJob(.single))
        defer { export.finishJob(busy) }
        let url = tempDirectory.appendingPathComponent("DSC001.jpg")

        do {
            try await writePromise(providers[0], to: url)
            XCTFail("a drag must not start a second full-size render")
        } catch is ExportJobBusyError {
        }

        let renders = await engine.renderRequests.count
        XCTAssertEqual(renders, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testPromisesOfOneDragRenderOneAtATimeWithoutRefusingEachOther() async throws {
        let engine = FakeRenderEngine()
        let (workflow, _) = makeWorkflow(engine: engine)
        let providers = workflow.macDelivery.libraryDragProviders(
            for: workflow.libraryDragFiles(for: makeRequest(names: ["A.ARW", "B.ARW"])))
        let first = tempDirectory.appendingPathComponent("A.jpg")
        let second = tempDirectory.appendingPathComponent("B.jpg")

        // A destination may ask for both files at once. The second must wait for the first rather
        // than be refused by the job gate.
        let firstWrite = try startWrite(providers[0], to: first)
        let secondWrite = try startWrite(providers[1], to: second)
        try await firstWrite.value
        try await secondWrite.value

        let renders = await engine.renderRequests.count
        XCTAssertEqual(renders, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.path))
    }

    // MARK: File names

    func testFileNamesUseTheSourceStemAndDisambiguateCollisions() throws {
        let (workflow, _) = makeWorkflow(engine: FakeRenderEngine())

        let providers = workflow.macDelivery.libraryDragProviders(
            for: workflow.libraryDragFiles(for: makeRequest(names: [
                "DSC001.ARW", "dsc001.cr3", "DSC001.ARW", "Trip.2024 Day 1.dng",
            ])))

        XCTAssertEqual(
            try providers.map(fileName(of:)),
            [
                "DSC001.jpg", "dsc001 2.jpg", "DSC001 3.jpg", "Trip.2024 Day 1.jpg",
            ])
    }

    func testFileNamesNeverCarryTheLookName() throws {
        let (workflow, _) = makeWorkflow(engine: FakeRenderEngine())
        let cube = try Fixtures.writeCube(
            Fixtures.identityCubeText(size: 2, title: "Teal Look"), named: "teal.cube",
            in: tempDirectory
        )
        let look = try CubeLUT(url: cube)
        let request = ExportBatchRequest(
            items: makeRequest(names: ["DSC002.ARW"]).items, document: EditDocument(), lut: look
        )

        let providers = workflow.macDelivery.libraryDragProviders(
            for: workflow.libraryDragFiles(for: request))

        XCTAssertEqual(try providers.map(fileName(of:)), ["DSC002.jpg"])
    }
}
