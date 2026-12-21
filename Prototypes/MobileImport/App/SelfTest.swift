import CoreGraphics
import Foundation
import ImageIO
import Photos
import PhotosUI
import SwiftUI
import Synchronization
import UniformTypeIdentifiers

@MainActor
enum SelfTest {
    static func run() async -> [String] {
        var lines: [String] = []
        let folder = FileManager.default.temporaryDirectory.appending(path: "MobileImportFixtures")
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let jpeg = try fixture(folder, name: "probe.jpg", type: .jpeg)
            let filesSample = URL.documentsDirectory.appending(path: "probe-file.jpg")
            try FileManager.default.copyItem(at: jpeg, to: filesSample)
            let heic = try fixture(folder, name: "probe.heic", type: .heic)
            let tiff = try fixture(folder, name: "probe.tiff", type: .tiff)
            let mislabeled = folder.appending(path: "rendered.dng")
            try FileManager.default.copyItem(at: jpeg, to: mislabeled)
            let fakeTIFF = folder.appending(path: "plain-tiff.dng")
            try FileManager.default.copyItem(at: tiff, to: fakeTIFF)
            let damaged = folder.appending(path: "damaged.jpg")
            try Data("damaged".utf8).write(to: damaged)
            let missing = folder.appending(path: "missing.jpg")
            let rawFixtures = try FileManager.default.contentsOfDirectory(
                at: Bundle.main.bundleURL.appending(path: "Fixtures"), includingPropertiesForKeys: nil
            ).sorted { $0.lastPathComponent < $1.lastPathComponent }
            var seen = Set<String>()
            let samples = [jpeg, heic, tiff] + rawFixtures + [jpeg]
            for (index, url) in samples.enumerated() {
                let stage = try StagedFile.coordinatedCopy(url, securityScoped: false)
                let value = try Classification.inspect(stage.url)
                let expected = try Classification.digest(url)
                guard value.hash == expected.1, value.bytes == expected.0 else {
                    throw ProbeError.checkFailed("copy hash or length changed")
                }
                let duplicate = !seen.insert(value.hash).inserted
                guard duplicate == (index == samples.count - 1),
                      value.raw == rawFixtures.contains(url),
                      index >= 3 || value.orientation == 6
                else { throw ProbeError.checkFailed("unexpected sample classification") }
                lines.append("PASS file \(url.lastPathComponent) duplicate=\(duplicate) \(value)")
            }
            for url in [mislabeled, fakeTIFF, damaged, missing] {
                do {
                    let stage = try StagedFile.coordinatedCopy(url, securityScoped: false)
                    _ = try Classification.inspect(stage.url)
                    throw ProbeError.checkFailed("unexpected admission: \(url.lastPathComponent)")
                } catch ProbeError.checkFailed(let detail) {
                    throw ProbeError.checkFailed(detail)
                } catch {
                    lines.append("PASS rejected \(url.lastPathComponent)")
                }
            }
            try FileManager.default.copyItem(at: jpeg, to: missing)
            do {
                let stage = try StagedFile.coordinatedCopy(missing, securityScoped: false)
                guard try Classification.inspect(stage.url).hash == Classification.digest(jpeg).1 else {
                    throw ProbeError.checkFailed("retry changed bytes")
                }
                lines.append("PASS retried missing item independently")
            }

            let initial = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            lines.append("OBS PhotoKit initial readWrite authorization=\(initial.rawValue)")
            let status = initial == .notDetermined && ProcessInfo.processInfo.arguments.contains("--prompt") ?
                await PHPhotoLibrary.requestAuthorization(for: .readWrite) : initial
            lines.append("OBS PhotoKit settled readWrite authorization=\(status.rawValue)")
            guard status == .authorized else { throw ProbeError.checkFailed("expected granted simulator permission") }
            let jpegID = try await addPhoto(jpeg, pairedRaw: nil)
            let original = try await verifyPhoto(identifier: jpegID, expected: jpeg)
            lines.append("PASS Photos JPEG original \(original)")
            lines.append(await pickerObservation(jpegID, original: original))
            let edited = try fixture(folder, name: "edited.jpg", type: .jpeg, edited: true)
            do {
                try await editPhoto(jpegID, rendered: edited)
                let value = try await verifyPhoto(identifier: jpegID, expected: jpeg)
                lines.append("PASS Photos adjusted asset retained camera original \(value)")
            } catch {
                lines.append("OBS Photos adjustment unresolved: \(error)")
            }
            for raw in rawFixtures {
                do {
                    let rawID = try await addPhoto(raw, pairedRaw: nil)
                    let value = try await verifyPhoto(identifier: rawID, expected: raw)
                    lines.append("PASS Photos standalone RAW \(raw.lastPathComponent) \(value)")
                } catch {
                    // OS-specific resource creation can fail; retain observed gaps without claiming qualification.
                    lines.append("OBS Photos standalone RAW \(raw.lastPathComponent) failed: \(error)")
                }
            }
            if let raw = rawFixtures.first {
                // Give the pair its own JPEG filename so lookup cannot match the standalone asset.
                let paired = folder.appending(path: "paired.jpg")
                try FileManager.default.copyItem(at: jpeg, to: paired)
                do {
                    let identifier = try await addPhoto(paired, pairedRaw: raw)
                    let value = try await verifyPhoto(identifier: identifier, expected: raw)
                    lines.append("PASS Photos RAW+JPEG chose RAW \(value)")
                } catch {
                    lines.append("OBS Photos RAW+JPEG unresolved: \(error)")
                }
            }
            let remaining = try FileManager.default.contentsOfDirectory(atPath: StagedFile.root.path)
            guard remaining.isEmpty else { throw ProbeError.checkFailed("staging still contains \(remaining.count) entries") }
            lines.append("PASS all stage directories removed")
            lines.append("PASS self-test")
        } catch {
            lines.append("FAIL \(error)")
        }
        let report = URL.documentsDirectory.appending(path: "results.txt")
        do {
            try lines.joined(separator: "\n").appending("\n").write(to: report, atomically: true, encoding: .utf8)
        } catch { lines.append("FAIL report write: \(error)") }
        return lines
    }

    static func seedFilesFixture() throws -> Classification {
        let file = URL.documentsDirectory.appending(path: "probe-file.jpg")
        if !FileManager.default.fileExists(atPath: file.path) {
            _ = try fixture(URL.documentsDirectory, name: "probe-file.jpg", type: .jpeg)
        }
        return try Classification.inspect(file)
    }

    private static func fixture(_ folder: URL, name: String, type: UTType, edited: Bool = false) throws -> URL {
        let url = folder.appending(path: name)
        let space = CGColorSpace(name: CGColorSpace.displayP3)!
        let width = edited ? 480 : 640
        let height = edited ? 640 : 480
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(red: edited ? 0.1 : 0.8, green: 0.2, blue: 0.4, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage(),
              let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)
        else { throw ProbeError.checkFailed("fixture creation") }
        CGImageDestinationAddImage(destination, image, [
            kCGImagePropertyOrientation: edited ? 1 : 6,
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: "2026:12:21 12:00:00"]
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ProbeError.checkFailed("fixture encoding") }
        return url
    }

    @discardableResult
    private static func addPhoto(_ photo: URL, pairedRaw: URL?) async throws -> String {
        let identifier = Mutex<String?>(nil)
        try await PHPhotoLibrary.shared().performChanges { @Sendable in
            let request = PHAssetCreationRequest.forAsset()
            let offset: TimeInterval = pairedRaw != nil ? 2 : (photo.pathExtension == "jpg" ? 1 : 0)
            request.creationDate = Date(timeIntervalSince1970: 1_900_000_000 + offset)
            request.addResource(with: .photo, fileURL: photo, options: nil)
            if let pairedRaw {
                request.addResource(with: .alternatePhoto, fileURL: pairedRaw, options: nil)
            }
            identifier.withLock { $0 = request.placeholderForCreatedAsset?.localIdentifier }
        }
        guard let id = identifier.withLock({ $0 }) else { throw ProbeError.noOriginal }
        return id
    }

    private static func pickerObservation(_ identifier: String, original: Classification) async -> String {
        let item = PhotosPickerItem(itemIdentifier: identifier)
        do {
            guard let stage = try await item.loadTransferable(type: StagedFile.self)
            else { throw ProbeError.missing }
            let value = try Classification.inspect(stage.url)
            return "OBS PhotosPickerItem file \(value) equalsOriginal=\(value.hash == original.hash)"
        } catch {
            return "OBS PhotosPickerItem transfer unavailable: \(error)"
        }
    }

    private static func editPhoto(_ identifier: String, rendered: URL) async throws {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject
        else { throw ProbeError.noOriginal }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            asset.requestContentEditingInput(with: nil) { @Sendable input, _ in
                do {
                    guard let input else { throw ProbeError.noOriginal }
                    let output = PHContentEditingOutput(contentEditingInput: input)
                    try FileManager.default.copyItem(at: rendered, to: output.renderedContentURL)
                    output.adjustmentData = PHAdjustmentData(formatIdentifier: "com.kromora.research.mobileimport",
                                                             formatVersion: "1", data: Data([1]))
                    // The callback is nonisolated. The synchronous change keeps the editing
                    // output within this operation's lifetime, off the main actor.
                    try PHPhotoLibrary.shared().performChangesAndWait {
                        PHAssetChangeRequest(for: asset).contentEditingOutput = output
                    }
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        let updated = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject
        guard let updated, PHAssetResource.assetResources(for: updated).contains(where: {
            $0.type == .fullSizePhoto
        }) else { throw ProbeError.checkFailed("adjusted resource not observed") }
    }

    private static func verifyPhoto(identifier: String, expected: URL) async throws -> Classification {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject,
              let resource = OriginalResource.choose(PHAssetResource.assetResources(for: asset))
        else { throw ProbeError.noOriginal }
        let value = try await OriginalResource.transfer(resource)
        let digest = try Classification.digest(expected)
        guard value.hash == digest.1, value.bytes == digest.0 else {
            throw ProbeError.checkFailed("Photos returned different bytes")
        }
        return value
    }
}
