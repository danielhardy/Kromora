import CryptoKit
import Darwin
import Foundation

/// A bounded, store-only transport for a verified canonical package snapshot. The active library
/// remains a directory; this file is only an interchange representation.
struct PortableLibraryTransferArchive {
    static let magic = Data("KRMA-X01".utf8)
    static let maximumHeaderBytes = 16 * 1024 * 1024
    static let maximumEntryCount = 100_000
    static let maximumPayloadBytes: UInt64 = 1 << 40
    static let chunkSize = 64 * 1024

    typealias CapacityProvider = @Sendable (URL) throws -> UInt64

    private static let volumeCapacity: CapacityProvider = { url in
        var volumeURL = url
        while !FileManager.default.fileExists(atPath: volumeURL.path) {
            let parent = volumeURL.deletingLastPathComponent()
            guard parent != volumeURL else { throw Failure.insufficientSpace }
            volumeURL = parent
        }
        guard let capacity = try volumeURL.resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey]
        ).volumeAvailableCapacityForImportantUsage, capacity >= 0
        else { throw Failure.insufficientSpace }
        return UInt64(capacity)
    }

    struct Inventory: Codable, Equatable, Sendable {
        struct Entry: Codable, Equatable, Sendable {
            let path: String
            let size: UInt64
            let sha256: String
        }
        let libraryID: UUID
        let entries: [Entry]

        var snapshotFiles: [PortableLibrarySnapshotFile] {
            entries.map { .init(relativePath: $0.path, byteCount: $0.size, checksum: $0.sha256) }
        }
    }

    enum Failure: Error, Equatable {
        case invalid, integrity, insufficientSpace, destinationExists, cancelled
    }

    /// The sibling files an export creates before publication, so a job interrupted by a crash can
    /// remove exactly its own.
    static func partialURLs(for transactionID: UUID, destination: URL) -> [URL] {
        let folder = destination.deletingLastPathComponent()
        return [
            folder.appendingPathComponent(
                ".kromora-transfer-snapshot-\(transactionID.uuidString).kromoralibrary",
                isDirectory: true),
            folder.appendingPathComponent(".kromora-transfer-\(transactionID.uuidString).staging"),
        ]
    }

    /// Captures an open library under its existing writer lease so foreground editing sessions
    /// can export without releasing ownership or racing accepted mutations.
    @discardableResult
    static func export(
        package: PortableLibraryPackage, holding lease: PortablePackageLease, to destination: URL,
        transactionID: UUID = UUID(),
        isCancelled: @Sendable () -> Bool = { false }
    ) throws -> PortableLibrarySnapshotIdentity {
        let snapshot = partialURLs(for: transactionID, destination: destination)[0]
        defer { try? FileManager.default.removeItem(at: snapshot) }
        let captured = try PortableLibraryBackup.run(
            package: package, holding: lease, to: snapshot, isCancelled: isCancelled)
        let exported = try export(
            snapshotAt: snapshot, to: destination, transactionID: transactionID,
            isCancelled: isCancelled)
        guard captured.checkpointDigest == exported.checkpointDigest else {
            throw Failure.integrity
        }
        return exported
    }

    /// Writes a verified snapshot to a new archive using a sibling temporary file and atomic
    /// publication. Existing destinations are never replaced.
    @discardableResult
    static func export(
        snapshotAt root: URL, to destination: URL,
        transactionID: UUID = UUID(),
        isCancelled: @Sendable () -> Bool = { false },
        capacityProvider: CapacityProvider = volumeCapacity,
        afterInventoryVerification: @Sendable () throws -> Void = {},
        beforePublication: @Sendable () throws -> Void = {}
    ) throws -> PortableLibrarySnapshotIdentity {
        let source = try PortableLibraryBackup.verifiedInventory(at: root, isCancelled: isCancelled)
        let inventory = Inventory(
            libraryID: source.identity.libraryID,
            entries: source.files.map {
                .init(path: $0.relativePath, size: $0.byteCount, sha256: $0.checksum)
            })
        let total = try validate(inventory)
        let header = try encoded(inventory)
        try afterInventoryVerification()
        let fm = FileManager.default
        guard !fm.fileExists(atPath: destination.path) else { throw Failure.destinationExists }
        let capacity = try capacityProvider(destination.deletingLastPathComponent())
        let (required, overflow) = total.addingReportingOverflow(UInt64(header.count + 72))
        guard !overflow, required <= capacity else { throw Failure.insufficientSpace }
        let createdParents = try createMissingDirectories(
            at: destination.deletingLastPathComponent(), fileManager: fm)
        var published = false
        defer {
            if !published {
                // createdParents is deepest-first, so children are removed before parents.
                for directory in createdParents {
                    // rmdir refuses a non-empty directory, so content another process
                    // placed there is never deleted.
                    _ = directory.path.withCString { Darwin.rmdir($0) }
                }
            }
        }
        let staging = partialURLs(for: transactionID, destination: destination)[1]
        guard fm.createFile(atPath: staging.path, contents: nil) else { throw Failure.invalid }
        defer { try? fm.removeItem(at: staging) }
        let output = try FileHandle(forWritingTo: staging)
        defer { try? output.close() }
        try output.write(contentsOf: magic)
        try output.write(contentsOf: Data(String(format: "%08x", header.count).utf8))
        try output.write(contentsOf: Data(hash(header).utf8))
        try output.write(contentsOf: header)
        for entry in inventory.entries {
            try checkCancellation(isCancelled)
            let input = try openVerifiedEntry(PackagePath(entry.path), in: root)
            defer { try? input.close() }
            guard
                try copy(input, to: output, size: entry.size, isCancelled: isCancelled)
                    == entry.sha256,
                try input.read(upToCount: 1)?.isEmpty != false
            else { throw Failure.integrity }
        }
        try output.synchronize()
        try output.close()
        try beforePublication()
        guard renamex_np(staging.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw Failure.destinationExists
        }
        published = true
        return source.identity
    }

    /// Verifies and unpacks into a new directory. The caller can then pass that directory to
    /// PortableLibraryRestore, which performs semantic validation, instance allocation and registry publication.
    @discardableResult
    static func importArchive(
        at archive: URL, to snapshotDirectory: URL,
        availableBytes: UInt64? = nil,
        isCancelled: @Sendable () -> Bool = { false },
        capacityProvider: CapacityProvider = volumeCapacity,
        beforePublication: @Sendable () throws -> Void = {}
    ) throws -> Inventory {
        let input = try FileHandle(forReadingFrom: archive)
        defer { try? input.close() }
        guard try read(input, count: magic.count) == magic,
            let headerLength = Int(
                String(decoding: try read(input, count: 8), as: UTF8.self), radix: 16),
            headerLength > 0, headerLength <= maximumHeaderBytes
        else { throw Failure.invalid }
        let headerDigest = String(decoding: try read(input, count: 64), as: UTF8.self)
        let header = try read(input, count: headerLength)
        guard hash(header) == headerDigest else { throw Failure.integrity }
        let inventory = try JSONDecoder().decode(Inventory.self, from: header)
        let total = try validate(inventory)
        let capacity = try availableBytes ?? capacityProvider(snapshotDirectory.deletingLastPathComponent())
        let (required, overflow) = total.multipliedReportingOverflow(by: 2)
        guard !overflow, required <= capacity else { throw Failure.insufficientSpace }
        let payloadOffset = try input.offset()
        guard try input.seekToEnd() == payloadOffset + total else { throw Failure.integrity }
        try input.seek(toOffset: payloadOffset)
        let fm = FileManager.default
        guard !fm.fileExists(atPath: snapshotDirectory.path) else {
            throw Failure.destinationExists
        }
        let staging = snapshotDirectory.deletingLastPathComponent().appendingPathComponent(
            ".kromora-unpack-\(UUID().uuidString).staging")
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: staging) }
        for entry in inventory.entries {
            try checkCancellation(isCancelled)
            let url = try PackagePath(entry.path).url(in: staging)
            try fm.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            guard fm.createFile(atPath: url.path, contents: nil) else { throw Failure.invalid }
            let output = try FileHandle(forWritingTo: url)
            defer { try? output.close() }
            guard
                try copy(input, to: output, size: entry.size, isCancelled: isCancelled)
                    == entry.sha256
            else {
                throw Failure.integrity
            }
            try output.synchronize()
        }
        let actual = try PortableLibraryBackup.verifiedInventory(
            at: staging, isCancelled: isCancelled)
        guard actual.identity.libraryID == inventory.libraryID,
            actual.files == inventory.snapshotFiles
        else {
            throw Failure.integrity
        }
        try checkCancellation(isCancelled)
        try beforePublication()
        guard renamex_np(staging.path, snapshotDirectory.path, UInt32(RENAME_EXCL)) == 0 else {
            throw Failure.destinationExists
        }
        return inventory
    }

    private static func validate(_ inventory: Inventory) throws -> UInt64 {
        guard !inventory.entries.isEmpty, inventory.entries.count <= maximumEntryCount else {
            throw Failure.invalid
        }
        var seen = Set<String>()
        var spellings: [String: String] = [:]
        var directories = Set<String>()
        var total: UInt64 = 0
        for entry in inventory.entries {
            let path = entry.path
            let allowed =
                path == "manifest.json" || path == "Catalog/LibraryID"
                || path.hasPrefix("Catalog/Membership/")
                || path.hasPrefix("Assets/") || path.hasPrefix("Looks/")
                || path.hasPrefix("Recovery/Quarantine/")
            guard allowed, PackagePath.isLexicallySafe(path), path.utf8.count <= 1024,
                entry.sha256.utf8.count == 64,
                entry.sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                seen.insert(path).inserted
            else { throw Failure.invalid }
            var prefix = ""
            for component in path.split(separator: "/") {
                guard component.utf8.count <= 255 else { throw Failure.invalid }
                prefix += (prefix.isEmpty ? "" : "/") + component
                let key = prefix.precomposedStringWithCanonicalMapping.lowercased()
                if let prior = spellings[key], !prior.utf8.elementsEqual(prefix.utf8) {
                    throw Failure.invalid
                }
                spellings[key] = prefix
                if prefix != path { directories.insert(prefix) }
            }
            let (next, overflow) = total.addingReportingOverflow(entry.size)
            guard !overflow, next <= maximumPayloadBytes else { throw Failure.invalid }
            total = next
        }
        guard seen.contains("manifest.json"), seen.isDisjoint(with: directories) else {
            throw Failure.invalid
        }
        return total
    }

    private static func encoded(_ inventory: Inventory) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(inventory)
        guard data.count <= maximumHeaderBytes else { throw Failure.invalid }
        return data
    }

    private static func createMissingDirectories(at url: URL, fileManager: FileManager) throws -> [URL] {
        var missing: [URL] = []
        var cursor = url.standardizedFileURL
        while !fileManager.fileExists(atPath: cursor.path) {
            missing.append(cursor)
            let parent = cursor.deletingLastPathComponent()
            guard parent != cursor else { throw Failure.invalid }
            cursor = parent
        }
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        return missing
    }

    private static func openVerifiedEntry(_ path: PackagePath, in root: URL) throws -> FileHandle {
        let resolvedRoot = root.resolvingSymlinksInPath().standardizedFileURL
        var directoryFD = Darwin.open(resolvedRoot.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard directoryFD >= 0 else { throw posixError() }
        let components = path.relativePath.split(separator: "/").map(String.init)
        for (index, component) in components.enumerated() {
            let isLast = index == components.count - 1
            let fd = component.withCString { name in
                Darwin.openat(directoryFD, name, O_RDONLY | O_NOFOLLOW | (isLast ? 0 : O_DIRECTORY))
            }
            guard fd >= 0 else {
                _ = Darwin.close(directoryFD)
                throw posixError()
            }
            _ = Darwin.close(directoryFD)
            directoryFD = fd
        }
        return FileHandle(fileDescriptor: directoryFD, closeOnDealloc: true)
    }

    private static func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
    private static func read(_ handle: FileHandle, count: Int) throws -> Data {
        var data = Data()
        while data.count < count {
            guard let part = try handle.read(upToCount: count - data.count), !part.isEmpty else {
                throw Failure.integrity
            }
            data.append(part)
        }
        return data
    }
    private static func checkCancellation(_ cancelled: @Sendable () -> Bool) throws {
        if cancelled() { throw Failure.cancelled }
    }
    private static func copy(
        _ input: FileHandle, to output: FileHandle, size: UInt64,
        isCancelled: @Sendable () -> Bool
    ) throws -> String {
        var remaining = size
        var digest = SHA256()
        while remaining > 0 {
            try checkCancellation(isCancelled)
            let amount = Int(min(UInt64(chunkSize), remaining))
            let bytes = try read(input, count: amount)
            digest.update(data: bytes)
            try output.write(contentsOf: bytes)
            remaining -= UInt64(bytes.count)
        }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
