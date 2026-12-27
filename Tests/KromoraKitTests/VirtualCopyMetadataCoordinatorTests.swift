import XCTest
@testable import KromoraKit

private actor ReadGate {
    private var continuations: [PortablePhotoAssetID: CheckedContinuation<VirtualCopyPresentation, Never>] = [:]
    private var waiters: [PortablePhotoAssetID: CheckedContinuation<Void, Never>] = [:]
    private(set) var reads: [PortablePhotoAssetID] = []

    func read(_ id: PortablePhotoAssetID) async -> VirtualCopyPresentation {
        reads.append(id)
        waiters.removeValue(forKey: id)?.resume()
        return await withCheckedContinuation { continuations[id] = $0 }
    }

    func waitUntilStarted(_ id: PortablePhotoAssetID, count: Int = 1) async {
        if reads.filter({ $0 == id }).count >= count { return }
        await withCheckedContinuation { waiters[id] = $0 }
    }

    func release(_ id: PortablePhotoAssetID, _ value: VirtualCopyPresentation) {
        continuations.removeValue(forKey: id)?.resume(returning: value)
    }
}

@MainActor
final class VirtualCopyMetadataCoordinatorTests: XCTestCase {
    private func make(_ gate: ReadGate) -> (VirtualCopyMetadataCoordinator, () -> Int) {
        (VirtualCopyMetadataCoordinator(reader: { await gate.read($0) }), { 0 })
    }

    func testGettersPerformNoReadsAndSameAssetDoesNotRefresh() async {
        let gate = ReadGate()
        let (coordinator, _) = make(gate)
        let a = PortablePhotoAssetID(), parent = PortablePhotoAssetID()
        coordinator.activeAssetChanged(to: a)
        await gate.waitUntilStarted(a)
        XCTAssertFalse(coordinator.canCreate)
        await gate.release(a, .available(copyOf: parent, spaceEstimate: .init(requiredBytes: 10, availableBytes: 20)))
        await coordinator.settleForTest()
        for _ in 0..<5 { _ = coordinator.sourceDescription; _ = coordinator.canCreate }
        coordinator.activeAssetChanged(to: a)
        let reads = await gate.reads
        XCTAssertEqual(reads, [a])
        XCTAssertEqual(coordinator.sourceDescription, "Virtual copy of \(parent.raw.prefix(8))")
        XCTAssertTrue(coordinator.canCreate)
    }

    func testLateResultForPreviousAssetIsRejected() async {
        let gate = ReadGate()
        let (coordinator, _) = make(gate)
        let a = PortablePhotoAssetID(), b = PortablePhotoAssetID()
        coordinator.activeAssetChanged(to: a)
        await gate.waitUntilStarted(a)
        coordinator.activeAssetChanged(to: b)
        await gate.waitUntilStarted(b)
        await gate.release(a, .available(copyOf: PortablePhotoAssetID(), spaceEstimate: nil))
        await Task.yield()
        XCTAssertEqual(coordinator.presentation, .unknown)
        await gate.release(b, .available(copyOf: nil, spaceEstimate: nil))
        await coordinator.settleForTest()
        XCTAssertEqual(coordinator.presentation, .available(copyOf: nil, spaceEstimate: nil))
        XCTAssertNil(coordinator.sourceDescription)
    }

    func testNoSourceClearsAndShutdownRejectsLatePublication() async {
        let gate = ReadGate()
        let (coordinator, _) = make(gate)
        let a = PortablePhotoAssetID()
        coordinator.activeAssetChanged(to: a)
        await gate.waitUntilStarted(a)
        coordinator.activeAssetChanged(to: nil)
        XCTAssertEqual(coordinator.presentation, .unknown)
        await gate.release(a, .available(copyOf: PortablePhotoAssetID(), spaceEstimate: nil))
        await Task.yield()
        XCTAssertEqual(coordinator.presentation, .unknown, "cancelled read must not publish")
        coordinator.activeAssetChanged(to: a)
        await gate.waitUntilStarted(a)
        let shutdown = Task { await coordinator.shutdown() }
        await gate.release(a, .available(copyOf: nil, spaceEstimate: nil))
        await shutdown.value
        XCTAssertEqual(coordinator.presentation, .unknown)
        coordinator.activeAssetChanged(to: a)
        XCTAssertEqual(coordinator.presentation, .unknown)
    }

    func testMainActorStaysResponsiveWhileReaderIsBlocked() async {
        let gate = ReadGate()
        let (coordinator, _) = make(gate)
        let a = PortablePhotoAssetID()
        coordinator.activeAssetChanged(to: a)
        await gate.waitUntilStarted(a)
        var sentinel = false
        await MainActor.run { sentinel = true }
        XCTAssertTrue(sentinel)
        await gate.release(a, .unknown)
        await coordinator.shutdown()
    }

    func testInsufficientSpaceIsReportedWithRequiredAndAvailableBytes() async {
        let gate = ReadGate()
        let (coordinator, _) = make(gate)
        let source = PortablePhotoAssetID()
        coordinator.activeAssetChanged(to: source)
        await gate.waitUntilStarted(source)
        await gate.release(
            source,
            .available(copyOf: nil, spaceEstimate: .init(requiredBytes: 200, availableBytes: 100))
        )
        await coordinator.settleForTest()

        XCTAssertEqual(coordinator.spaceEstimate?.hasRoom, false)
        XCTAssertEqual(
            coordinator.spaceEstimate?.message,
            "Not enough free space: a copy needs about 200 bytes; 100 bytes available"
        )
    }

    func testRefreshRereadsFreeSpaceWithoutDroppingTheSnapshot() async {
        let gate = ReadGate()
        let (coordinator, _) = make(gate)
        let source = PortablePhotoAssetID()
        let short = VirtualCopyPresentation.available(
            copyOf: nil, spaceEstimate: .init(requiredBytes: 200, availableBytes: 100))
        coordinator.activeAssetChanged(to: source)
        await gate.waitUntilStarted(source)
        await gate.release(source, short)
        await coordinator.settleForTest()

        coordinator.refresh()
        XCTAssertEqual(coordinator.presentation, short, "a reread must not blank the controls")
        await gate.waitUntilStarted(source, count: 2)
        await gate.release(
            source, .available(copyOf: nil, spaceEstimate: .init(requiredBytes: 200, availableBytes: 300)))
        await coordinator.settleForTest()

        XCTAssertEqual(coordinator.spaceEstimate?.hasRoom, true)
        await coordinator.shutdown()
    }

    func testRealPackageOriginalAndCopyAndMissingRecord() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VCM-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let packageURL = dir.appendingPathComponent("L.kromoralibrary")
        let package = try PortableLibraryPackage.create(at: packageURL)
        let sourceURL = dir.appendingPathComponent("p.jpg")
        try Data("portrait".utf8).write(to: sourceURL)
        let lease = try PortablePackageLease.acquire(at: packageURL)
        let imported = try package.importSources([.init(url: sourceURL)], lease: lease)
        try lease.release()
        let original = try XCTUnwrap(imported.imported.first).assetID
        let session = try PortableLibrarySession(at: packageURL)
        let copy = try await session.createVirtualCopy(of: original).assetID

        let coordinator = VirtualCopyMetadataCoordinator(
            reader: VirtualCopyMetadataCoordinator.packageReader(package))
        coordinator.activeAssetChanged(to: copy)
        await coordinator.settleForTest()
        XCTAssertEqual(coordinator.sourceDescription, "Virtual copy of \(original.raw.prefix(8))")
        coordinator.activeAssetChanged(to: original)
        XCTAssertNil(coordinator.sourceDescription, "previous label must not leak")
        await coordinator.settleForTest()
        XCTAssertNil(coordinator.sourceDescription)
        XCTAssertTrue(coordinator.canCreate)
        coordinator.activeAssetChanged(to: PortablePhotoAssetID())
        await coordinator.settleForTest()
        XCTAssertFalse(coordinator.canCreate)
        await coordinator.shutdown()
    }

    func testScheduledSessionCreatesIndependentCopyIncrementally() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VCS-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let packageURL = dir.appendingPathComponent("L.kromoralibrary")
        let package = try PortableLibraryPackage.create(at: packageURL)
        let sourceURL = dir.appendingPathComponent("p.jpg")
        try Data("portrait".utf8).write(to: sourceURL)
        let lease = try PortablePackageLease.acquire(at: packageURL)
        let imported = try package.importSources([.init(url: sourceURL)], lease: lease)
        try lease.release()
        let original = try XCTUnwrap(imported.imported.first).assetID
        let session = try PortableLibrarySession(at: packageURL, scheduler: ImageWorkScheduler())

        let copy = try await session.createVirtualCopy(of: original)

        XCTAssertNotEqual(copy.assetID, original)
        XCTAssertTrue(copy.displayName.contains("Copy"))
        let record = try package.readAssetRecord(for: copy.assetID)
        XCTAssertEqual(record.copyOfAssetID, original)
        let indexed = session.queryController.index.entries.map(\.assetID)
        XCTAssertTrue(indexed.contains(copy.assetID) && indexed.contains(original))
        await session.shutdown()
    }

    func testVirtualCopyIsDistinctAndTrashRestoreKeepsSourceRelationship() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VCM-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let packageURL = dir.appendingPathComponent("L.kromoralibrary")
        let package = try PortableLibraryPackage.create(at: packageURL)
        let sourceURL = dir.appendingPathComponent("p.jpg")
        try Data("portrait".utf8).write(to: sourceURL)
        let lease = try PortablePackageLease.acquire(at: packageURL)
        let imported = try package.importSources([.init(url: sourceURL)], lease: lease)
        try lease.release()
        let original = try XCTUnwrap(imported.imported.first).assetID
        let session = try PortableLibrarySession(at: packageURL)

        let first = try await session.createVirtualCopy(of: original)
        let second = try await session.createVirtualCopy(of: original)
        XCTAssertNotEqual(first.assetID, original)
        XCTAssertNotEqual(first.assetID, second.assetID)
        XCTAssertEqual(try package.readAssetRecord(for: first.assetID).copyOfAssetID, original)
        XCTAssertEqual(try package.readAssetRecord(for: second.assetID).copyOfAssetID, original)
        XCTAssertEqual(try package.readAssetRecord(for: original).copyOfAssetID, nil)

        // The same removal discards a copy whose edits could not be saved.
        try session.removeFromLibrary(first.assetID)
        XCTAssertEqual(session.assetCount, 2)
        await session.shutdown()
        let restoreLease = try PortablePackageLease.acquire(at: packageURL)
        _ = try package.restoreFromQuarantine(first.assetID, lease: restoreLease)
        XCTAssertEqual(try package.readAssetRecord(for: first.assetID).copyOfAssetID, original)
        try restoreLease.release()
    }

    func testVirtualCopyInsufficientSpaceAndInterruptedImportPublishNoCopy() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VCM-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let packageURL = dir.appendingPathComponent("L.kromoralibrary")
        let package = try PortableLibraryPackage.create(at: packageURL)
        let sourceURL = dir.appendingPathComponent("p.jpg")
        try Data("portrait".utf8).write(to: sourceURL)
        let lease = try PortablePackageLease.acquire(at: packageURL)
        let imported = try package.importSources([.init(url: sourceURL)], lease: lease)
        let original = try XCTUnwrap(imported.imported.first).assetID
        let managedURL = try package.embeddedSourceURL(for: package.readAssetRecord(for: original))
        let source = PortablePackageImportSource(url: managedURL, name: "p — Copy.jpg")
        let before = try package.readMembershipShard(PortableLibraryPackage.shard(for: original)).entries

        XCTAssertThrowsError(
            try package.importSources(
                [source], lease: lease,
                options: .init(
                    duplicatePolicy: .importAnyway,
                    virtualCopyOf: original,
                    availableCapacityProvider: { _ in 0 }
                )
            )
        ) { error in
            guard case .insufficientSpace = error as? PortablePackageImportError else {
                return XCTFail("expected an insufficient-space error, got \(error)")
            }
        }
        let interrupted = try package.importSources(
            [source], lease: lease,
            options: .init(
                duplicatePolicy: .importAnyway,
                copyMode: .streamed,
                virtualCopyOf: original
            ),
            faultInjector: PortablePackageFaultInjector(failingAt: .diskFull)
        )
        XCTAssertTrue(interrupted.imported.isEmpty)
        XCTAssertEqual(interrupted.failures.count, 1)
        let after = try package.readMembershipShard(PortableLibraryPackage.shard(for: original)).entries
        XCTAssertEqual(after, before, "failed copy transactions publish no asset or relationship")
        try lease.release()
    }

    func testVirtualCopyFailsWhenManagedSourceDisappearsWithoutChangingMembership() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VCM-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let packageURL = dir.appendingPathComponent("L.kromoralibrary")
        let package = try PortableLibraryPackage.create(at: packageURL)
        let sourceURL = dir.appendingPathComponent("p.jpg")
        try Data("portrait".utf8).write(to: sourceURL)
        let lease = try PortablePackageLease.acquire(at: packageURL)
        let imported = try package.importSources([.init(url: sourceURL)], lease: lease)
        let original = try XCTUnwrap(imported.imported.first).assetID
        try lease.release()
        let session = try PortableLibrarySession(at: packageURL)
        let managedURL = try package.embeddedSourceURL(for: package.readAssetRecord(for: original))
        try FileManager.default.removeItem(at: managedURL)
        do {
            _ = try await session.createVirtualCopy(of: original)
            XCTFail("a missing managed original cannot be copied")
        } catch {
            XCTAssertTrue(
                error.localizedDescription.contains("could not be copied: "),
                "the importer's reason is kept: \(error.localizedDescription)")
        }
        XCTAssertEqual(session.assetCount, 1)
        await session.shutdown()
    }
}

@MainActor
private extension VirtualCopyMetadataCoordinator {
    /// Awaits the in-flight read without shutting the coordinator down.
    func settleForTest() async { await pendingReadForTest?.value }
}
