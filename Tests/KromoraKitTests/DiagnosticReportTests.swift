import XCTest

@testable import KromoraKit

@MainActor
final class DiagnosticReportTests: XCTestCase {
    private static let secrets = [
        "/Users/jane.appleseed", "Jane", "appleseed", "Honeymoon", "IMG_4471", "Leica", "59.3293",
        "jane@example.com",
    ]
    private static let secretText =
        "/Users/jane.appleseed/Pictures/Honeymoon/IMG_4471.DNG Leica 59.3293 jane@example.com"

    private func seededSources() -> DiagnosticSources {
        let secretURL = URL(fileURLWithPath: Self.secretText)
        var document = EditDocument()
        document.light.exposure = 1.23
        let states: [LedgerExportItem.State] = [
            .failed, .failed, .photosFailed, .needsConfirmation, .inPhotos,
        ]
        let items = states.map {
            LedgerExportItem(
                name: "Jane Honeymoon IMG_4471", url: secretURL,
                bookmarkData: Data(Self.secretText.utf8), document: document,
                outputName: "IMG_4471.jpg", state: $0, reason: Self.secretText)
        }
        var sources = DiagnosticSources(deviceClass: .iPad)
        sources.operatingSystem = OperatingSystemVersion(
            majorVersion: 27, minorVersion: 1, patchVersion: 0)
        sources.appMetadata = KromoraAboutMetadata(infoDictionary: [
            "CFBundleShortVersionString": Self.secretText,
            "KromoraGitCommit": "jane@example.com",
        ])
        sources.outputDestinations = [ExportFormat.jpeg.utType.identifier]
        sources.rawCapabilities = .everyGateOpen
        sources.libraryOpen = .failed(Self.secretText)
        sources.librarySwitchFailed = true
        sources.editStore = .writeFailure(Self.secretText)
        sources.previewFailed = true
        sources.photosAccessDenied = true
        sources.exports = [
            LedgerExportJob(
                libraryID: UUID(), options: ExportOptions(), directoryName: "Honeymoon",
                items: items)
        ]
        sources.transfers = [
            LedgerTransferJob(
                kind: .export, accessBookmark: Data(Self.secretText.utf8), accessURL: secretURL,
                fileName: "Jane.kromoralibrary", libraryID: UUID(), failure: Self.secretText)
        ]
        return sources
    }

    func testReportContainsNoSeededPathsNamesOrMetadata() {
        let sources = seededSources()
        let text = DiagnosticReport(sources: sources).text

        for secret in Self.secrets {
            XCTAssertFalse(text.localizedCaseInsensitiveContains(secret), secret)
        }
        XCTAssertFalse(text.contains("/"), "no paths or URLs")
        XCTAssertFalse(text.contains("1.23"), "no edit values")
        XCTAssertFalse(text.contains(sources.exports[0].id.uuidString))
        XCTAssertFalse(text.contains(sources.transfers[0].libraryID!.uuidString), "no identifiers")
    }

    func testReportListsDeviceCapabilitiesFailureCodesAndVersions() {
        let text = DiagnosticReport(sources: seededSources()).text

        for line in [
            "version: unknown", "build: unknown", "platform: iPadOS", "os_version: 27.1.0",
            "device_class: iPad", "export.encode.JPEG: yes", "export.encode.HEIF: no",
            "raw.probed: yes", "raw.highlightRecovery: yes", "library.open_failed: 1",
            "library.switch_failed: 1", "edits.save_failed: 1", "render.preview_failed: 1",
            "photos.access_denied: 1", "export.render_failed: 2",
            "export.photos_delivery_failed: 1", "export.photos_delivery_unconfirmed: 1",
            "transfer.failed: 1", "library_format: 1",
            "render_policy: \(RenderPipeline.pixelEpoch)",
        ] {
            XCTAssertTrue(text.contains("\n\(line)\n"), "missing \(line) in:\n\(text)")
        }
    }

    func testEditRecordFailuresHaveDistinctCodesWithoutTheirDetail() {
        for (status, code) in [
            (EditDocumentStore.Status.corrupt(Self.secretText), "edits.record_corrupt: 1"),
            (.packageFailure(Self.secretText), "edits.package_read_failed: 1"),
        ] {
            var sources = DiagnosticSources(deviceClass: .iPhone)
            sources.editStore = status
            let text = DiagnosticReport(sources: sources).text
            XCTAssertTrue(text.contains(code))
            XCTAssertFalse(text.contains("jane"))
        }
    }

    func testEmptyReportSaysThereAreNoFailures() {
        let report = DiagnosticReport(sources: DiagnosticSources(deviceClass: .iPhone))

        XCTAssertTrue(report.failures.isEmpty)
        XCTAssertTrue(report.text.contains("[failures]\nnone\n"))
        XCTAssertTrue(report.text.contains("raw.probed: no"))
    }

    func testGeneratingSharesNothingUntilAskedAndSharesThePreviewedText() async {
        let model = DiagnosticReportModel { "report" }
        await model.generate()

        XCTAssertEqual(model.state, .ready("report"))
        XCTAssertNil(model.shareRequest, "generating must not transmit")

        model.requestShare()
        XCTAssertEqual(model.shareRequest, "report")
        model.finishSharing()
        XCTAssertNil(model.shareRequest)
    }

    func testEmptyAndFailedGenerationCannotBeShared() async {
        struct Failure: Error {}
        for model in [
            DiagnosticReportModel { "" },
            DiagnosticReportModel { throw Failure() },
        ] {
            await model.generate()
            XCTAssertEqual(model.state, .failed)
            model.requestShare()
            XCTAssertNil(model.shareRequest)
        }
    }

    func testCancelDropsTheReportAndAnyShare() async {
        let model = DiagnosticReportModel { "report" }
        await model.generate()
        model.requestShare()
        model.cancel()

        XCTAssertNil(model.shareRequest)
        model.requestShare()
        XCTAssertNil(model.shareRequest)
    }

    func testCancelDuringGenerationDiscardsTheResult() async {
        let (gate, release) = AsyncStream<Void>.makeStream()
        let (started, didStart) = AsyncStream<Void>.makeStream()
        let model = DiagnosticReportModel {
            didStart.yield()
            for await _ in gate { break }
            return "late"
        }
        let task = Task { await model.generate() }
        for await _ in started { break }
        model.cancel()
        release.yield()
        await task.value

        XCTAssertEqual(model.state, .generating)
        model.requestShare()
        XCTAssertNil(model.shareRequest)
    }
}
