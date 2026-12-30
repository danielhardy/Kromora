import Foundation
import XCTest

@testable import KromoraKit

/// An edit or photo switch while a revision selection is in flight. These run the real history and
/// persistence coordinators against a real package; only the selection is gated.
@MainActor
final class EditHistorySelectionRaceTests: TempDirectoryTestCase {
    /// Forwards to the package store, holding one selection after the pointer has moved.
    private actor GatedSelectStore: EditHistoryStore {
        let base: EditDocumentStore
        private var armed = false
        private var hasEntered = false
        private var entered: CheckedContinuation<Void, Never>?
        private var release: CheckedContinuation<Void, Never>?

        init(_ base: EditDocumentStore) { self.base = base }

        func arm() { armed = true }
        func waitUntilEntered() async {
            if hasEntered { return }
            await withCheckedContinuation { entered = $0 }
        }
        func open() {
            release?.resume()
            release = nil
        }

        func selectRevision(_ revision: UInt64, for source: EditSourceReference) async throws {
            try await base.selectRevision(revision, for: source)
            guard armed else { return }
            armed = false
            hasEntered = true
            entered?.resume()
            entered = nil
            await withCheckedContinuation { release = $0 }
        }
        func historySnapshot(for source: EditSourceReference) async throws -> PortablePackageEditHistorySnapshot {
            try await base.historySnapshot(for: source)
        }
        func currentRevision(for source: EditSourceReference) async throws -> UInt64 {
            try await base.currentRevision(for: source)
        }
        func saveSnapshot(_ document: EditDocument, named name: String, for source: EditSourceReference) async throws {
            try await base.saveSnapshot(document, named: name, for: source)
        }
        func save(_ document: EditDocument, for source: EditSourceReference) async throws {
            try await base.save(document, for: source)
        }
        func saveVirtualCopy(
            _ document: EditDocument, for copy: EditSourceReference, copiedFrom source: EditSourceReference
        ) async throws {
            try await base.saveVirtualCopy(document, for: copy, copiedFrom: source)
        }
    }

    @MainActor private final class Host {
        var reference: EditSourceReference?
        var document = EditDocument()
        var adoptCount = 0
        var statuses: [String] = []
    }

    private struct Fixture {
        let package: PortableLibraryPackage
        let store: GatedSelectStore
        let persistence: EditPersistenceCoordinator
        let coordinator: EditHistoryCoordinator
        let host: Host
        let photo: EditSourceReference
        let otherPhoto: EditSourceReference
        /// Exposures 0.1, 0.2 and 0.3, oldest first; the last is current.
        let revisions: [PortablePackageEditRevision]
    }

    private enum Selection: CaseIterable { case restore, navigate }
    private enum Interruption { case edit, photoSwitch, editThenPhotoSwitch, editAndRevert }

    func testEditDuringSelectionKeepsEveryRevisionAndIsDisplayedAndStored() async throws {
        for selection in Selection.allCases {
            try await run(selection, interruptedBy: .edit)
        }
    }

    func testPhotoSwitchDuringSelectionLeavesTheFirstPhotoConsistent() async throws {
        for selection in Selection.allCases {
            try await run(selection, interruptedBy: .photoSwitch)
        }
    }

    func testEditThenPhotoSwitchDuringSelectionStoresTheEdit() async throws {
        for selection in Selection.allCases {
            try await run(selection, interruptedBy: .editThenPhotoSwitch)
        }
    }

    func testEditRevertedDuringSelectionLeavesDisplayedAndStoredEqual() async throws {
        for selection in Selection.allCases {
            try await run(selection, interruptedBy: .editAndRevert)
        }
    }

    private func run(
        _ selection: Selection, interruptedBy interruption: Interruption,
        file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        let fixture = try await makeFixture("\(selection)-\(interruption)")
        let host = fixture.host
        let photo = fixture.photo
        let target = fixture.revisions[0].revision
        await fixture.coordinator.refresh()?.value
        await fixture.store.arm()

        let task =
            switch selection {
            case .restore: fixture.coordinator.restore(target)
            case .navigate: fixture.coordinator.navigate(target, direction: .undo)
            }
        await fixture.store.waitUntilEntered()

        // What the editor does for an accepted edit: publish it and force a save.
        func edit(_ exposure: Double) {
            host.document.light.exposure = exposure
            fixture.persistence.enqueue(host.document, for: photo, reportsStatus: true, force: true)
        }
        var expected = 0.3
        switch interruption {
        case .edit:
            edit(0.9)
            expected = 0.9
        case .photoSwitch:
            host.reference = fixture.otherPhoto
            host.document = EditDocument()
        case .editThenPhotoSwitch:
            edit(0.9)
            expected = 0.9
            host.reference = fixture.otherPhoto
            host.document = EditDocument()
        case .editAndRevert:
            edit(0.9)
            edit(0.3)
        }
        await fixture.store.open()
        await task?.value
        let flushed = await fixture.persistence.flush()
        await fixture.coordinator.shutdown()

        let label = "\(selection) interrupted by \(interruption)"
        XCTAssertEqual(flushed, .success, label, file: file, line: line)
        XCTAssertEqual(fixture.persistence.state(for: photo.assetID), .acknowledged, label, file: file, line: line)
        XCTAssertTrue(fixture.persistence.intentConflicts.isEmpty, label, file: file, line: line)
        XCTAssertEqual(host.adoptCount, 0, label, file: file, line: line)
        XCTAssertEqual(host.statuses, [], label, file: file, line: line)
        if host.reference == photo {
            XCTAssertEqual(host.document.light.exposure, expected, label, file: file, line: line)
        }

        let reopened = try PortableLibraryPackage.open(at: fixture.package.rootURL)
        let current = try reopened.readEditRevision(for: photo.portableAssetID)
        XCTAssertEqual(current.document.light.exposure, expected, label, file: file, line: line)
        let listed = try reopened.readEditHistory(for: photo.portableAssetID).map(\.revision)
        XCTAssertTrue(
            listed.starts(with: fixture.revisions.map(\.revision)), "\(label): \(listed)",
            file: file, line: line)
    }

    private func makeFixture(_ name: String) async throws -> Fixture {
        let packageURL = tempDirectory.appendingPathComponent("\(name).kromoralibrary")
        let package = try PortableLibraryPackage.create(at: packageURL)
        let lease = try PortablePackageLease.acquire(at: packageURL)
        addTeardownBlock { try? lease.release() }
        var references: [EditSourceReference] = []
        for index in 0..<2 {
            let url = tempDirectory.appendingPathComponent("\(name)-\(index).jpg")
            let data = Data("race source \(name) \(index)".utf8)
            try data.write(to: url)
            let asset = try XCTUnwrap(
                package.importSources([.init(url: url)], lease: lease).imported.first)
            references.append(EditSourceReference(
                assetID: .file(url),
                portableIdentity: PortablePhotoIdentity(
                    assetID: asset.assetID,
                    sourceFingerprint: .data(data, decoderVersion: "test"))))
        }
        let photo = references[0]
        let base = EditDocumentStore(package: package, lease: lease)
        var document = EditDocument()
        for exposure in [0.1, 0.2, 0.3] {
            document.light.exposure = exposure
            try await base.save(document, for: photo)
        }
        let revisions = try await base.history(for: photo)

        let store = GatedSelectStore(base)
        let persistence = EditPersistenceCoordinator(store: base, waitForCheckpoint: {})
        let host = Host()
        host.reference = photo
        host.document = document
        let coordinator = EditHistoryCoordinator(
            store: store,
            environment: .init(
                activeSourceReference: { host.reference },
                currentDocument: { host.document },
                endUndoGrouping: {},
                flushPersistence: { await persistence.flush() == .success },
                holdPersistence: { await persistence.hold($0.assetID) },
                releasePersistence: { persistence.release($0.assetID) },
                hasPendingEdit: { persistence.isDirty($0.assetID) },
                adoptRestoredRevision: { _, _, _, _ in host.adoptCount += 1 },
                adoptNavigatedRevision: { _, _ in host.adoptCount += 1 },
                reportStatus: { host.statuses.append($0) }
            )
        )
        return Fixture(
            package: package, store: store, persistence: persistence, coordinator: coordinator,
            host: host, photo: photo, otherPhoto: references[1], revisions: revisions)
    }
}
