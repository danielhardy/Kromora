import CryptoKit
import Foundation
import XCTest
@testable import KromoraKit

final class OriginalSettingsBundleTests: XCTestCase {
    private struct CompanionWriteFailure: Error {}

    private func makeRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    /// A companion streamed through a writer is checksummed from the staged file, across more than
    /// one hashing chunk, and the manifest records exactly the bytes the writer produced.
    func testStreamedCompanionIsChecksummedFromItsStagedFile() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("Photo.\(OriginalSettingsBundle.fileExtension)")
        let companion = Data((0..<(3 << 20) + 17).map { UInt8($0 % 251) })

        try await OriginalSettingsBundle.create(
            source: ImageSource(data: Data("original".utf8), nativeExtent: .zero),
            sourceName: "Photo.raw",
            document: EditDocument(),
            destination: destination,
            locationMetadataIncluded: false,
            rendered: .init(filename: "Photo_rendered.tif") { url in try companion.write(to: url) }
        )

        let manifest = try OriginalSettingsBundle.verify(at: destination)
        XCTAssertEqual(manifest.renderedFilename, "Photo_rendered.tif")
        XCTAssertEqual(manifest.renderedSHA256, SHA256.hash(data: companion).hexString)
        XCTAssertEqual(
            try Data(contentsOf: destination.appendingPathComponent("Photo_rendered.tif")), companion
        )
    }

    func testVerificationRejectsChangedStreamedCompanion() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("Photo.\(OriginalSettingsBundle.fileExtension)")
        try await OriginalSettingsBundle.create(
            source: ImageSource(data: Data("original".utf8), nativeExtent: .zero),
            sourceName: "Photo.raw",
            document: EditDocument(),
            destination: destination,
            locationMetadataIncluded: false,
            rendered: .init(filename: "Photo_rendered.tif") { url in try Data("companion".utf8).write(to: url) }
        )
        try Data("tampered".utf8).write(to: destination.appendingPathComponent("Photo_rendered.tif"))

        XCTAssertThrowsError(try OriginalSettingsBundle.verify(at: destination)) { error in
            guard case OriginalSettingsBundle.BundleError.checksumMismatch(let filename) = error else {
                return XCTFail("expected a checksum mismatch, got \(error)")
            }
            XCTAssertEqual(filename, "Photo_rendered.tif")
        }
    }

    /// A companion that fails mid-write publishes nothing: no bundle, and no staging folder left
    /// beside it, even though the writer already put partial bytes on disk.
    func testFailedCompanionWriteLeavesNoBundleOrStagingFolder() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("Photo.\(OriginalSettingsBundle.fileExtension)")

        do {
            try await OriginalSettingsBundle.create(
                source: ImageSource(data: Data("original".utf8), nativeExtent: .zero),
                sourceName: "Photo.raw",
                document: EditDocument(),
                destination: destination,
                locationMetadataIncluded: false,
                rendered: .init(filename: "Photo_rendered.tif") { url in
                    try Data("incomplete".utf8).write(to: url)
                    throw CompanionWriteFailure()
                }
            )
            XCTFail("a failed companion write must not publish a bundle")
        } catch is CompanionWriteFailure {
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }

    /// Cancelling while the companion is mid-write stops the bundle at the writer and removes the
    /// partial companion with its staging folder, so nothing is published or left behind.
    func testCancelledCompanionWriteLeavesNoBundleOrStagingFolder() async throws {
        let root = try makeRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("Photo.\(OriginalSettingsBundle.fileExtension)")
        let (started, startedSignal) = AsyncStream<Void>.makeStream()

        let bundle = Task {
            try await OriginalSettingsBundle.create(
                source: ImageSource(data: Data("original".utf8), nativeExtent: .zero),
                sourceName: "Photo.raw",
                document: EditDocument(),
                destination: destination,
                locationMetadataIncluded: false,
                rendered: .init(filename: "Photo_rendered.tif") { url in
                    try Data("incomplete".utf8).write(to: url)
                    startedSignal.yield()
                    try await Task.sleep(for: .seconds(60))
                }
            )
        }
        var signals = started.makeAsyncIterator()
        _ = await signals.next()
        bundle.cancel()

        do {
            try await bundle.value
            XCTFail("a cancelled bundle must not report success")
        } catch is CancellationError {
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
    }
    func testBundleIncludesUnmodifiedOriginalAndVerifiableSettings() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let original = Data("original image bytes".utf8)
        let document = EditDocument(
            adjustments: [.exposure(ev: 0.75)],
            lut: LUTSettings(lutID: LUTID(raw: "example-look"), intensity: 0.42))
        let destination = root.appendingPathComponent("Photo.\(OriginalSettingsBundle.fileExtension)")

        try await OriginalSettingsBundle.create(
            source: ImageSource(data: original, nativeExtent: .zero),
            sourceName: "Photo.raw",
            document: document,
            destination: destination,
            locationMetadataIncluded: false
        )

        let manifest = try OriginalSettingsBundle.verify(at: destination)
        XCTAssertEqual(manifest.originalFilename, "Photo.raw")
        XCTAssertEqual(manifest.originalSHA256, SHA256.hash(data: original).hexString)
        XCTAssertTrue(manifest.originalsAreReadOnly)
        XCTAssertFalse(manifest.locationMetadataIncluded)
        XCTAssertEqual(
            try Data(contentsOf: destination.appendingPathComponent("Photo.raw")), original
        )
        XCTAssertEqual(try JSONDecoder().decode(
            EditDocument.self,
            from: Data(contentsOf: destination.appendingPathComponent(OriginalSettingsBundle.settingsFilename))
        ), document)
    }

    func testVerificationRejectsChangedOriginal() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("Photo.\(OriginalSettingsBundle.fileExtension)")
        try await OriginalSettingsBundle.create(
            source: ImageSource(data: Data("original".utf8), nativeExtent: .zero),
            sourceName: "Photo.raw",
            document: EditDocument(),
            destination: destination,
            locationMetadataIncluded: false
        )
        try Data("modified".utf8).write(to: destination.appendingPathComponent("Photo.raw"))

        XCTAssertThrowsError(try OriginalSettingsBundle.verify(at: destination))
    }

    func testVerificationRejectsChangedSettings() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let destination = root.appendingPathComponent("Photo.\(OriginalSettingsBundle.fileExtension)")
        try await OriginalSettingsBundle.create(
            source: ImageSource(data: Data("original".utf8), nativeExtent: .zero),
            sourceName: "Photo.raw",
            document: EditDocument(),
            destination: destination,
            locationMetadataIncluded: false
        )
        try Data("changed settings".utf8).write(
            to: destination.appendingPathComponent(OriginalSettingsBundle.settingsFilename)
        )

        XCTAssertThrowsError(try OriginalSettingsBundle.verify(at: destination))
    }
}
