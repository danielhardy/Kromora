import CryptoKit
import Foundation
import XCTest

@testable import KromoraKit

// P0-06 experiment, deliberately outside the shipping module. Exercises a store-only archive
// using the historical backup inventory model, without restoring its active-directory swap.
private struct TransferInventory: Codable, Equatable {
    struct Entry: Codable, Equatable {
        var path: String
        var size: UInt64
        var sha256: String
    }

    var libraryID: UUID
    var entries: [Entry]

    func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(self)
    }

    func checkpoint() throws -> String { transferHash(try encoded()) }
}

private func transferHash(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

private enum TransferFailure: Error, Equatable {
    case invalid, dirty, integrity, space, incompatible, publication
}

private enum TransferProbe {
    static let magic = Data("KRMA-X01".utf8)
    static let chunk = 64 * 1024
    static let maxHeader = 16 * 1024 * 1024
    static let maxEntries = 100_000
    static let maxBytes: UInt64 = 1 << 40
    static var fm: FileManager { FileManager.default }

    static func canonical(_ path: String) -> Bool {
        path == "manifest.json" || path.hasPrefix("Catalog/Membership/")
            || path.hasPrefix("Assets/") || path.hasPrefix("Looks/")
            || path.hasPrefix("Recovery/Quarantine/")
    }

    static func inventory(_ root: URL) throws -> TransferInventory {
        // Unlike the historical implementation, quarantine is durable user data. Refuse dirty
        // packages rather than silently dropping transactions that need recovery.
        for directory in ["Recovery/Transactions", "Recovery/Staging"] {
            let url = root.appendingPathComponent(directory)
            if fm.fileExists(atPath: url.path), !((try fm.contentsOfDirectory(atPath: url.path)).isEmpty) {
                throw TransferFailure.dirty
            }
        }
        let package: PortableLibraryPackage
        do {
            package = try PortableLibraryPackage.open(at: root)
        } catch let error as PortablePackageError {
            // KRMA-1319: package admission refuses typed at open; the transfer gate maps it
            // to the same incompatible outcome its own check below produces.
            if case .incompatiblePackage = error { throw TransferFailure.incompatible }
            throw error
        }
        try compatibility(package)
        let report = try PortableLibraryValidation.run(at: root, options: .criticalOnly)
        guard report.isValid else { throw TransferFailure.integrity }
        // Enumerate explicitly, including hidden entries, and propagate errors.
        var entries: [TransferInventory.Entry] = []
        func walk(_ path: String) throws {
            let url = try PackagePath(path).url(in: root)
            let attributes = try fm.attributesOfItem(atPath: url.path)
            switch attributes[.type] as? FileAttributeType {
            case .typeDirectory:
                for name in try fm.contentsOfDirectory(atPath: url.path) {
                    try walk(path + "/" + name)
                }
            case .typeRegular:
                guard (attributes[.referenceCount] as? NSNumber)?.intValue == 1 else {
                    throw TransferFailure.invalid
                }
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let size = try handle.seekToEnd()
                try handle.seek(toOffset: 0)
                entries.append(.init(path: path, size: size, sha256: try stream(handle, count: size)))
            default:
                throw TransferFailure.invalid
            }
        }
        for path in ["manifest.json", "Catalog/Membership", "Assets", "Looks", "Recovery/Quarantine"] {
            if fm.fileExists(atPath: root.appendingPathComponent(path).path) { try walk(path) }
        }
        let result = TransferInventory(libraryID: package.manifest.libraryID, entries: entries.sorted { $0.path < $1.path })
        _ = try preflight(result, available: maxBytes)
        return result
    }

    static func compatibility(_ package: PortableLibraryPackage) throws {
        let manifest = package.manifest
        guard manifest.formatVersion == 1, manifest.recoveryFormatVersion == 1,
              manifest.minimumReaderVersion == "1.0", !manifest.featureFlags.values.contains(true) else {
            throw TransferFailure.incompatible
        }
    }

    static func preflight(_ inventory: TransferInventory, available: UInt64) throws -> UInt64 {
        guard inventory.entries.count <= maxEntries else { throw TransferFailure.invalid }
        var exact = Set<String>()
        var spellings: [String: String] = [:]
        var directories = Set<String>()
        var total: UInt64 = 0
        for entry in inventory.entries {
            let path = entry.path
            guard canonical(path), PackagePath.isLexicallySafe(path), path.utf8.count <= 1024,
                  entry.sha256.utf8.count == 64, entry.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  exact.insert(path).inserted else { throw TransferFailure.invalid }
            var prefix = ""
            for component in path.split(separator: "/") {
                guard component.utf8.count <= 255 else { throw TransferFailure.invalid }
                prefix += (prefix.isEmpty ? "" : "/") + component
                let key = prefix.precomposedStringWithCanonicalMapping.lowercased()
                if let existing = spellings[key], !existing.utf8.elementsEqual(prefix.utf8) {
                    throw TransferFailure.invalid
                }
                spellings[key] = prefix
                if prefix != path { directories.insert(prefix) }
            }
            let (sum, overflow) = total.addingReportingOverflow(entry.size)
            guard !overflow, sum <= maxBytes else { throw TransferFailure.invalid }
            total = sum
        }
        guard exact.isDisjoint(with: directories), exact.contains("manifest.json") else { throw TransferFailure.invalid }
        guard total <= available else { throw TransferFailure.space }
        return total
    }

    static func writeHeader(_ inventory: TransferInventory, to handle: FileHandle) throws {
        let header = try inventory.encoded()
        guard header.count <= maxHeader else { throw TransferFailure.invalid }
        try handle.write(contentsOf: magic)
        try handle.write(contentsOf: Data(String(format: "%08x", header.count).utf8))
        try handle.write(contentsOf: Data(transferHash(header).utf8))
        try handle.write(contentsOf: header)
    }

    static func readExact(_ handle: FileHandle, count: Int) throws -> Data {
        var result = Data()
        while result.count < count {
            guard let bytes = try handle.read(upToCount: count - result.count), !bytes.isEmpty else {
                throw TransferFailure.integrity
            }
            result.append(bytes)
        }
        return result
    }

    static func stream(_ input: FileHandle, count: UInt64, output: FileHandle? = nil,
                       checkpoint: () throws -> Void = {}) throws -> String {
        var remaining = count
        var digest = SHA256()
        while remaining > 0 {
            try checkpoint()
            let bytes = try readExact(input, count: Int(min(UInt64(chunk), remaining)))
            digest.update(data: bytes)
            try output?.write(contentsOf: bytes)
            remaining -= UInt64(bytes.count)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func pack(_ root: URL, to archive: URL) throws -> TransferInventory {
        let lease = try PortablePackageLease.acquire(at: root)
        defer { try? lease.release() }
        let inventory = try inventory(root)
        let staging = archive.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        guard !fm.fileExists(atPath: archive.path), fm.createFile(atPath: staging.path, contents: nil) else {
            throw TransferFailure.publication
        }
        defer { try? fm.removeItem(at: staging) }
        let output = try FileHandle(forWritingTo: staging)
        defer { try? output.close() }
        try writeHeader(inventory, to: output)
        for entry in inventory.entries {
            let input = try FileHandle(forReadingFrom: PackagePath(entry.path).url(in: root))
            defer { try? input.close() }
            guard try stream(input, count: entry.size, output: output) == entry.sha256,
                  try input.read(upToCount: 1)?.isEmpty != false else { throw TransferFailure.integrity }
        }
        try output.synchronize()
        try output.close()
        try fm.moveItem(at: staging, to: archive)
        return inventory
    }

    static func restore(_ archive: URL, to destination: URL, available: UInt64 = maxBytes,
                        checkpoint: () throws -> Void = {}) throws -> TransferInventory {
        let input = try FileHandle(forReadingFrom: archive)
        defer { try? input.close() }
        guard try readExact(input, count: magic.count) == magic,
              let length = Int(String(decoding: try readExact(input, count: 8), as: UTF8.self), radix: 16),
              length > 0, length <= maxHeader else { throw TransferFailure.invalid }
        let checksum = String(decoding: try readExact(input, count: 64), as: UTF8.self)
        let header = try readExact(input, count: length)
        guard transferHash(header) == checksum else { throw TransferFailure.integrity }
        let expected = try JSONDecoder().decode(TransferInventory.self, from: header)
        let total = try preflight(expected, available: available)
        let payloadStart = try input.offset()
        guard try input.seekToEnd() == payloadStart + total else { throw TransferFailure.integrity }
        try input.seek(toOffset: payloadStart)
        let staging = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        for entry in expected.entries {
            try checkpoint()
            let url = try PackagePath(entry.path).url(in: staging)
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard fm.createFile(atPath: url.path, contents: nil) else { throw TransferFailure.publication }
            let output = try FileHandle(forWritingTo: url)
            defer { try? output.close() }
            guard try stream(input, count: entry.size, output: output, checkpoint: checkpoint) == entry.sha256 else {
                throw TransferFailure.integrity
            }
            try output.synchronize()
        }
        try fm.createDirectory(at: staging.appendingPathComponent("Assets"), withIntermediateDirectories: true)
        guard try inventory(staging) == expected else { throw TransferFailure.integrity }
        try checkpoint()
        guard !fm.fileExists(atPath: destination.path) else { throw TransferFailure.publication }
        try fm.moveItem(at: staging, to: destination)
        return expected
    }
}

final class MobileLibraryTransferPrototypeTests: TempDirectoryTestCase {
    private func fixture() throws -> (PortableLibraryPackage, PortablePhotoAssetID, PortablePhotoAssetID) {
        let package = try PortableLibraryPackage.create(at: tempDirectory.appendingPathComponent("source.kromoralibrary"))
        let lease = try PortablePackageLease.acquire(at: package.rootURL)
        defer { try? lease.release() }
        let inputs = try (1...2).map { index in
            let url = tempDirectory.appendingPathComponent("source-\(index).jpg")
            try Data(repeating: UInt8(index), count: 100_000).write(to: url)
            return PortablePackageImportSource(url: url)
        }
        let result = try package.importSources(inputs, lease: lease)
        let live = try XCTUnwrap(result.imported.first?.assetID)
        let trash = try XCTUnwrap(result.imported.last?.assetID)
        XCTAssertNotEqual(live, trash)
        _ = try package.appendEditRevision(for: live, document: EditDocument(light: .init(exposure: 0.75)),
                                           snapshotName: "Travel", lookBytes: [Data("# fixture LUT".utf8)], lease: lease)
        _ = try package.appendEditRevision(for: live, document: EditDocument(light: .init(exposure: 1.25)), lease: lease)
        _ = try package.appendEditRevision(for: trash, document: EditDocument(light: .init(exposure: -0.5)), lease: lease)
        _ = try package.removeFromLibrary(trash, lease: lease)
        let cache = package.rootURL.appendingPathComponent("Derived/Previews")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try Data("discardable".utf8).write(to: cache.appendingPathComponent("old.jpg"))
        return (package, live, trash)
    }

    func testRoundTripHistoryTrashLooksAndDivergence() async throws {
        let (source, live, trash) = try fixture()
        let archive = tempDirectory.appendingPathComponent("transfer")
        let expected = try TransferProbe.pack(source.rootURL, to: archive)
        let firstID = UUID()
        let secondID = UUID()
        let first = tempDirectory.appendingPathComponent("\(firstID).kromoralibrary")
        let second = tempDirectory.appendingPathComponent("\(secondID).kromoralibrary")
        XCTAssertEqual(try TransferProbe.restore(archive, to: first), expected)
        XCTAssertEqual(try TransferProbe.restore(archive, to: second), expected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.appendingPathComponent("Derived").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.appendingPathComponent("manifest.lock").path))
        let copy = try PortableLibraryPackage.open(at: first)
        XCTAssertEqual(copy.manifest.libraryID, source.manifest.libraryID)
        XCTAssertEqual(try copy.readAssetRecord(for: live), try source.readAssetRecord(for: live))
        let projectionRoot = tempDirectory.appendingPathComponent("projections")
        // Model the proposed local routing with the existing index builder. The projection's
        // library identity stays logical while its directory is keyed by local instance.
        let firstIndex = KromoraStorage.indexURL(for: firstID, in: projectionRoot)
        let secondIndex = KromoraStorage.indexURL(for: secondID, in: projectionRoot)
        XCTAssertNotEqual(firstIndex, secondIndex)
        let firstProjection = try await LibraryIndexProjection.rebuild(from: copy, to: firstIndex)
        let secondPackage = try PortableLibraryPackage.open(at: second)
        let secondProjection = try await LibraryIndexProjection.rebuild(from: secondPackage, to: secondIndex)
        XCTAssertEqual(firstProjection, secondProjection)
        XCTAssertEqual(firstProjection.entries.map(\.assetID), [live])
        XCTAssertEqual(try copy.readEditHistory(for: live), try source.readEditHistory(for: live))
        XCTAssertTrue(try copy.readEditHistory(for: live).contains { $0.snapshotName == "Travel" })
        let lease = try PortablePackageLease.acquire(at: first)
        _ = try copy.restoreFromQuarantine(trash, lease: lease)
        XCTAssertEqual(try copy.readEditSidecar(for: trash).native.document.light.exposure, -0.5)
        try lease.release()
        let restoredProjection = try await LibraryIndexProjection.rebuild(from: copy, to: firstIndex)
        XCTAssertEqual(Set(restoredProjection.entries.map(\.assetID)), [live, trash])
        XCTAssertEqual(try LibraryIndexProjection.load(from: secondIndex), secondProjection)
        let sourceLease = try PortablePackageLease.acquire(at: source.rootURL)
        _ = try source.appendEditRevision(for: live, document: EditDocument(light: .init(exposure: 2)), lease: sourceLease)
        try sourceLease.release()
        let a = try TransferProbe.inventory(source.rootURL).checkpoint()
        let b = try TransferProbe.inventory(first).checkpoint()
        let baseline = try expected.checkpoint()
        XCTAssertNotEqual(a, baseline)
        XCTAssertNotEqual(b, baseline)
        XCTAssertNotEqual(a, b)
        XCTAssertEqual(try TransferProbe.inventory(second).checkpoint(), baseline)
    }

    func testRestoreFailsWithoutReplacingOrPublishing() throws {
        let (source, _, _) = try fixture()
        let archive = tempDirectory.appendingPathComponent("transfer")
        let expected = try TransferProbe.pack(source.rootURL, to: archive)
        let candidate = tempDirectory.appendingPathComponent("candidate.kromoralibrary")
        func refused(_ error: TransferFailure, available: UInt64 = TransferProbe.maxBytes,
                     checkpoint: () throws -> Void = {}) throws {
            let before = try Set(FileManager.default.contentsOfDirectory(atPath: tempDirectory.path))
            XCTAssertThrowsError(try TransferProbe.restore(archive, to: candidate, available: available, checkpoint: checkpoint)) {
                XCTAssertEqual($0 as? TransferFailure, error)
            }
            XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: tempDirectory.path)), before)
            XCTAssertFalse(FileManager.default.fileExists(atPath: candidate.path))
            XCTAssertEqual(try TransferProbe.inventory(source.rootURL), expected)
        }
        try refused(.space, available: 1)
        var checkpoints = 0
        try refused(.publication) {
            checkpoints += 1
            if checkpoints == 8 { throw TransferFailure.publication }
        }
        XCTAssertThrowsError(try TransferProbe.restore(archive, to: source.rootURL))
        XCTAssertEqual(try TransferProbe.inventory(source.rootURL), expected)
        let bytes = try Data(contentsOf: archive)
        var corrupt = bytes
        corrupt[corrupt.count - 1] ^= 1
        try corrupt.write(to: archive)
        try refused(.integrity)
        try bytes.dropLast().write(to: archive)
        try refused(.integrity)
        try (bytes + Data([0])).write(to: archive)
        try refused(.integrity)
    }

    func testPathAndSizePreflightRejectsHostileInventory() throws {
        let manifest = TransferInventory.Entry(path: "manifest.json", size: 1, sha256: transferHash(Data([1])))
        func reject(_ paths: [String], size: UInt64 = 1) {
            let entries = paths.map { TransferInventory.Entry(path: $0, size: size, sha256: manifest.sha256) }
            XCTAssertThrowsError(try TransferProbe.preflight(.init(libraryID: UUID(), entries: [manifest] + entries), available: .max)) {
                XCTAssertEqual($0 as? TransferFailure, .invalid)
            }
        }
        reject(["Assets/../../escape"])
        reject(["/Assets/x"])
        reject(["Assets/a\\b"])
        reject(["Assets/a//b"])
        reject(["Assets/a", "Assets/a"])
        reject(["Assets/A/x", "Assets/a/y"])
        reject(["Assets/a", "Assets/a/x"])
        reject(["Assets/é/x", "Assets/e\u{301}/y"])
        reject(["Assets/./a"])
        reject(["Assets/a\0b"])
        reject(["Recovery/Transactions/journal"])
        reject(["Derived/cache"])
        reject(["Assets/x"], size: .max)
    }

    func testForgedArchiveInventoryAndMissingCanonicalFileFailBeforePublication() throws {
        let (source, _, _) = try fixture()
        let archive = tempDirectory.appendingPathComponent("forged")
        let expected = try TransferProbe.pack(source.rootURL, to: archive)
        let destination = tempDirectory.appendingPathComponent("candidate.kromoralibrary")
        var missing = expected
        missing.entries.removeAll { $0.path == "Catalog/Membership/00.json" }
        let output = try FileHandle(forWritingTo: archive)
        try output.truncate(atOffset: 0)
        try TransferProbe.writeHeader(missing, to: output)
        for entry in missing.entries {
            let bytes = try Data(contentsOf: PackagePath(entry.path).url(in: source.rootURL))
            try output.write(contentsOf: bytes)
        }
        try output.close()
        XCTAssertThrowsError(try TransferProbe.restore(archive, to: destination))
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        var malicious = expected
        malicious.entries.append(.init(path: "Assets/../../outside", size: 0,
                                       sha256: transferHash(Data())))
        let forged = try FileHandle(forWritingTo: archive)
        try forged.truncate(atOffset: 0)
        try TransferProbe.writeHeader(malicious, to: forged)
        try forged.close()
        XCTAssertThrowsError(try TransferProbe.restore(archive, to: destination)) {
            XCTAssertEqual($0 as? TransferFailure, .invalid)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDirectory.appendingPathComponent("outside").path))
        XCTAssertEqual(try TransferProbe.inventory(source.rootURL), expected)
    }

    func testSnapshotRejectsWriterDirtyStateLinksAndUnsupportedManifest() throws {
        let (source, _, _) = try fixture()
        let archive = tempDirectory.appendingPathComponent("transfer")
        let lease = try PortablePackageLease.acquire(at: source.rootURL)
        XCTAssertThrowsError(try TransferProbe.pack(source.rootURL, to: archive))
        try lease.release()
        let journal = source.rootURL.appendingPathComponent("Recovery/Transactions/test")
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: true)
        XCTAssertThrowsError(try TransferProbe.pack(source.rootURL, to: archive)) {
            XCTAssertEqual($0 as? TransferFailure, .dirty)
        }
        try FileManager.default.removeItem(at: journal)
        let link = source.rootURL.appendingPathComponent("Assets/link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: tempDirectory)
        XCTAssertThrowsError(try TransferProbe.pack(source.rootURL, to: archive))
        try FileManager.default.removeItem(at: link)
        let hardlink = source.rootURL.appendingPathComponent("Assets/hardlink")
        try FileManager.default.linkItem(at: source.rootURL.appendingPathComponent("manifest.json"), to: hardlink)
        XCTAssertThrowsError(try TransferProbe.pack(source.rootURL, to: archive))
        try FileManager.default.removeItem(at: hardlink)
        // Mutate the file directly: rewriteManifest now refuses to publish a manifest this
        // build cannot itself open (KRMA-1319 admission), which is the point of the fixture.
        let manifestURL = source.rootURL.appendingPathComponent("manifest.json")
        var manifestObject =
            try JSONSerialization.jsonObject(
                with: Data(contentsOf: manifestURL)) as! [String: Any]
        manifestObject["minimumReaderVersion"] = "99.0"
        try JSONSerialization.data(withJSONObject: manifestObject, options: [.sortedKeys])
            .write(to: manifestURL)
        // KRMA-1319: normal open now refuses this typed; the transfer gate fails closed too.
        XCTAssertThrowsError(try PortableLibraryPackage.open(at: source.rootURL)) { error in
            XCTAssertEqual(
                error as? PortablePackageError,
                .incompatiblePackage(.minimumReaderVersion(required: "99.0", supported: "1.0")))
        }
        XCTAssertThrowsError(try TransferProbe.pack(source.rootURL, to: archive)) {
            XCTAssertEqual($0 as? TransferFailure, .incompatible)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.path))
    }
}
