import Observation
import os
import XCTest

@testable import KromoraKit

/// The durable-history coordinator runs against a fake store and closures; no `AppViewModel`.
@MainActor
final class EditHistoryCoordinatorTests: XCTestCase {
    private final class Counter: Sendable {
        private let storage = OSAllocatedUnfairLock(initialState: 0)
        var value: Int { storage.withLock { $0 } }
        func increment() { storage.withLock { $0 += 1 } }
    }

    private actor FakeStore: EditHistoryStore {
        var revisions: [PortablePackageEditRevision] = []
        var current: UInt64 = 0
        var failReads = false
        var failSelect = false
        var failSnapshot = false
        var failCopy = false
        private(set) var calls: [String] = []
        private(set) var snapshots: [String] = []
        private(set) var savedDocuments: [EditDocument] = []
        private(set) var savedSources: [EditSourceReference] = []
        private(set) var copiedFromSources: [EditSourceReference] = []
        private var gate: CheckedContinuation<Void, Never>?
        private var gateEntered: CheckedContinuation<Void, Never>?
        private var gating = false
        private var gatingSelect = false
        private var holdReads = false
        private var heldTotal = 0
        private var heldReads: [Int: CheckedContinuation<Void, Never>] = [:]
        private var heldWaiter: (count: Int, continuation: CheckedContinuation<Void, Never>)?

        /// Every later history read captures its result on arrival, then waits for `releaseRead`.
        func holdReadsFromNowOn() { holdReads = true }
        func waitForHeldReads(_ count: Int) async {
            if heldTotal >= count { return }
            await withCheckedContinuation { heldWaiter = (count, $0) }
        }
        /// Release the held read that arrived `index`th (zero-based).
        func releaseRead(_ index: Int) {
            heldReads.removeValue(forKey: index)?.resume()
        }

        func armGate() { gating = true }
        /// Gates the next selection only, letting the history reads before it through.
        func armSelectGate() { gatingSelect = true }
        /// Suspends until the gated call (history read or snapshot write) has begun.
        func waitUntilGateEntered() async {
            if gate != nil { return }
            await withCheckedContinuation { gateEntered = $0 }
        }
        func releaseGate() {
            gate?.resume()
            gate = nil
        }
        private func passGate() async {
            guard gating else { return }
            gating = false
            await withCheckedContinuation { continuation in
                gate = continuation
                gateEntered?.resume()
                gateEntered = nil
            }
        }

        func set(revisions: [PortablePackageEditRevision], current: UInt64) {
            self.revisions = revisions
            self.current = current
        }
        func setFailReads(_ value: Bool) { failReads = value }
        func setFailSelect(_ value: Bool) { failSelect = value }
        func setFailSnapshot(_ value: Bool) { failSnapshot = value }
        func setFailCopy(_ value: Bool) { failCopy = value }

        func historySnapshot(for source: EditSourceReference) async throws -> PortablePackageEditHistorySnapshot {
            calls.append("history")
            let fails = failReads
            let snapshot = PortablePackageEditHistorySnapshot(revisions: revisions, currentRevision: current)
            await passGate()
            if holdReads {
                let index = heldTotal
                heldTotal += 1
                await withCheckedContinuation { continuation in
                    heldReads[index] = continuation
                    if let waiter = heldWaiter, heldTotal >= waiter.count {
                        heldWaiter = nil
                        waiter.continuation.resume()
                    }
                }
            }
            if fails { throw CocoaError(.fileReadUnknown) }
            return snapshot
        }
        func currentRevision(for source: EditSourceReference) async throws -> UInt64 {
            current
        }
        func selectRevision(_ revision: UInt64, for source: EditSourceReference) async throws {
            calls.append("select")
            if failSelect { throw CocoaError(.fileWriteUnknown) }
            if gatingSelect { (gatingSelect, gating) = (false, true) }
            await passGate()
            current = revision
        }
        func saveSnapshot(_ document: EditDocument, named name: String, for source: EditSourceReference) async throws {
            calls.append("snapshot")
            await passGate()
            if failSnapshot { throw CocoaError(.fileWriteUnknown) }
            snapshots.append(name)
            revisions.append(PortablePackageEditRevision(
                assetID: source.portableAssetID, revision: (revisions.last?.revision ?? 0) + 1,
                document: document, snapshotName: name
            ))
        }
        func save(_ document: EditDocument, for source: EditSourceReference) async throws {
            calls.append("save")
            savedDocuments.append(document)
            savedSources.append(source)
        }
        func saveVirtualCopy(
            _ document: EditDocument,
            for copy: EditSourceReference,
            copiedFrom source: EditSourceReference
        ) async throws {
            calls.append("copy")
            if failCopy { throw CocoaError(.fileWriteOutOfSpace) }
            savedDocuments.append(document)
            savedSources.append(copy)
            copiedFromSources.append(source)
        }
    }

    @MainActor
    private final class Host {
        var reference: EditSourceReference?
        var document = EditDocument()
        var flushResult = true
        var events: [String] = []
        var adopted: [(EditDocument, EditDocument)] = []
        var statuses: [String] = []
        var persistCurrentDocumentCount = 0
        var abandonedNavigations: [EditorDocumentCoordinator.DurableNavigationDirection] = []
        private var flushContinuation: CheckedContinuation<Void, Never>?
        private var flushEntered: CheckedContinuation<Void, Never>?
        var gateFlush = false

        func waitForFlush() async {
            if flushContinuation != nil { return }
            await withCheckedContinuation { flushEntered = $0 }
        }

        func releaseFlush() {
            flushContinuation?.resume()
            flushContinuation = nil
        }

        func flush() async -> Bool {
            events.append("flush")
            if gateFlush {
                gateFlush = false
                await withCheckedContinuation { continuation in
                    flushContinuation = continuation
                    flushEntered?.resume()
                    flushEntered = nil
                }
            }
            return flushResult
        }
    }

    private let referenceA = EditSourceReference(assetID: PhotoAssetID(rawValue: "a"))
    private let referenceB = EditSourceReference(assetID: PhotoAssetID(rawValue: "b"))

    private func revision(_ number: UInt64, exposure: Double, snapshot: String? = nil) -> PortablePackageEditRevision {
        var document = EditDocument()
        document.light.exposure = exposure
        return PortablePackageEditRevision(
            assetID: referenceA.portableAssetID, revision: number, document: document, snapshotName: snapshot
        )
    }

    private func makeCoordinator(
        store: FakeStore, host: Host
    ) -> EditHistoryCoordinator {
        EditHistoryCoordinator(
            store: store,
            environment: .init(
                activeSourceReference: { host.reference },
                currentDocument: { host.document },
                endUndoGrouping: { host.events.append("endGrouping") },
                flushPersistence: { await host.flush() },
                holdPersistence: { _ in await host.flush() },
                persistCurrentDocument: { host.persistCurrentDocumentCount += 1 },
                adoptRestoredRevision: { document, current, _, _ in
                    host.adopted.append((document, current))
                },
                adoptNavigatedRevision: { document, _ in host.document = document },
                navigateWithoutRevision: { host.abandonedNavigations.append($0) },
                reportStatus: { host.statuses.append($0) }
            )
        )
    }

    func testRefreshPublishesHistoryAndNotifies() async throws {
        let store = FakeStore()
        await store.set(
            revisions: [revision(1, exposure: 0.1), revision(2, exposure: 0.2)], current: 2)
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)
        let changeCount = Counter()
        withObservationTracking {
            _ = coordinator.history
        } onChange: {
            changeCount.increment()
        }

        await coordinator.refresh()?.value

        XCTAssertEqual(coordinator.history.map(\.revision), [1, 2])
        XCTAssertEqual(coordinator.currentRevision, 2)
        XCTAssertGreaterThan(changeCount.value, 0)
    }

    func testFailedDurableNavigationReportsFailureWithoutAdoptingDocument() async throws {
        let store = FakeStore()
        let old = revision(1, exposure: 0.2)
        let selected = revision(2, exposure: 0.8)
        await store.set(revisions: [old, selected], current: 2)
        let host = Host()
        host.reference = referenceA
        host.document = selected.document
        let coordinator = makeCoordinator(store: store, host: host)
        await coordinator.refresh()?.value
        await store.setFailSelect(true)

        await coordinator.navigate(old.revision, direction: .undo)?.value

        XCTAssertEqual(coordinator.currentRevision, selected.revision)
        XCTAssertEqual(host.document, selected.document)
        XCTAssertTrue(host.adopted.isEmpty)
        XCTAssertTrue(
            coordinator.failureMessage?.contains("Could not navigate edit history") == true)
    }

    func testDurableNavigationDoesNotAdoptOverAnEditMadeDuringSelection() async throws {
        let store = FakeStore()
        let selected = revision(2, exposure: 0.8)
        await store.set(revisions: [revision(1, exposure: 0.2), selected], current: 2)
        let host = Host()
        host.reference = referenceA
        host.document = selected.document
        let coordinator = makeCoordinator(store: store, host: host)
        await coordinator.refresh()?.value
        await store.armSelectGate()

        let navigation = coordinator.navigate(1, direction: .undo)
        await store.waitUntilGateEntered()
        var newerDocument = EditDocument()
        newerDocument.light.exposure = 0.9
        host.document = newerDocument
        await store.releaseGate()
        await navigation?.value

        XCTAssertEqual(host.document, newerDocument)
        XCTAssertTrue(host.adopted.isEmpty)
        XCTAssertEqual(host.persistCurrentDocumentCount, 1)
        let restored = await store.current
        XCTAssertEqual(restored, 2)
    }

    func testDurableNavigationSelectsNothingAfterAnEditMadeBeforeSelection() async throws {
        let store = FakeStore()
        let current = revision(2, exposure: 0.8)
        await store.set(revisions: [revision(1, exposure: 0.2), current], current: 2)
        let host = Host()
        host.reference = referenceA
        host.document = current.document
        let coordinator = makeCoordinator(store: store, host: host)
        await store.armGate()

        let navigation = coordinator.navigate(1, direction: .undo)
        await store.waitUntilGateEntered()
        host.document.light.exposure = 0.9
        await store.releaseGate()
        await navigation?.value

        let calls = await store.calls
        XCTAssertFalse(calls.contains("select"))
        XCTAssertEqual(host.document.light.exposure, 0.9)
    }

    func testDurableNavigationReadsTheTargetFromTheStoreWhenTheCachedListIsStale() async throws {
        let store = FakeStore()
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)
        await store.set(
            revisions: [revision(1, exposure: 0.1), revision(2, exposure: 0.8)], current: 1)

        await coordinator.navigate(2, direction: .redo)?.value

        XCTAssertEqual(host.document.light.exposure, 0.8)
        XCTAssertTrue(host.abandonedNavigations.isEmpty)
    }

    func testDurableNavigationToAMissingRevisionFallsBackInsteadOfDoingNothing() async throws {
        let store = FakeStore()
        await store.set(revisions: [revision(1, exposure: 0.1)], current: 1)
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)

        await coordinator.navigate(9, direction: .undo)?.value

        XCTAssertEqual(host.abandonedNavigations, [.undo])
        let calls = await store.calls
        XCTAssertFalse(calls.contains("select"))
    }

    func testRefreshIsIgnoredWhenActiveReferenceChangesDuringRead() async throws {
        let store = FakeStore()
        await store.set(revisions: [revision(1, exposure: 0.1)], current: 1)
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)

        let task = coordinator.refresh()
        host.reference = referenceB
        await task?.value

        XCTAssertTrue(coordinator.history.isEmpty)
        XCTAssertEqual(coordinator.currentRevision, 0)
    }

    func testStaleRefreshFailureDoesNotClearHistoryAfterReferenceChanges() async throws {
        let store = FakeStore()
        await store.set(revisions: [revision(1, exposure: 0.1)], current: 1)
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)
        await coordinator.refresh()?.value
        await store.setFailReads(true)

        let task = coordinator.refresh()
        host.reference = referenceB
        await task?.value

        XCTAssertEqual(coordinator.history.map(\.revision), [1])
        XCTAssertEqual(coordinator.currentRevision, 1)
    }

    /// Poll the main actor until `condition` holds; a stale publication would land well inside it.
    private func waitUntil(_ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<2_000 where !condition() { await Task.yield() }
        XCTAssertTrue(condition(), file: file, line: line)
    }

    func testOlderRefreshSuccessFinishingAfterNewerIsIgnored() async throws {
        let store = FakeStore()
        await store.set(revisions: [revision(1, exposure: 0.1)], current: 1)
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)
        await store.holdReadsFromNowOn()

        let older = try XCTUnwrap(coordinator.refresh())
        await store.waitForHeldReads(1)
        await store.set(revisions: [revision(1, exposure: 0.1), revision(2, exposure: 0.2)], current: 2)
        let newer = try XCTUnwrap(coordinator.refresh())
        await store.waitForHeldReads(2)

        await store.releaseRead(1)
        await newer.value
        XCTAssertEqual(coordinator.history.map(\.revision), [1, 2])
        XCTAssertEqual(coordinator.currentRevision, 2)

        await store.releaseRead(0)
        await older.value
        XCTAssertEqual(coordinator.history.map(\.revision), [1, 2], "the older read must not overwrite")
        XCTAssertEqual(coordinator.currentRevision, 2)
    }

    func testOlderRefreshFailureFinishingAfterNewerDoesNotClearHistory() async throws {
        let store = FakeStore()
        await store.set(revisions: [revision(1, exposure: 0.1)], current: 1)
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)
        await store.holdReadsFromNowOn()
        await store.setFailReads(true)

        let older = try XCTUnwrap(coordinator.refresh())
        await store.waitForHeldReads(1)
        await store.setFailReads(false)
        await store.set(revisions: [revision(1, exposure: 0.1), revision(2, exposure: 0.2)], current: 2)
        let newer = try XCTUnwrap(coordinator.refresh())
        await store.waitForHeldReads(2)

        await store.releaseRead(1)
        await newer.value
        await store.releaseRead(0)
        await older.value

        XCTAssertEqual(coordinator.history.map(\.revision), [1, 2])
        XCTAssertEqual(coordinator.currentRevision, 2)
    }

    func testRefreshFromAToBBackToAIgnoresTheFirstAReadEvenThoughSourceMatches() async throws {
        let store = FakeStore()
        await store.set(revisions: [revision(1, exposure: 0.1)], current: 1)
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)
        await store.holdReadsFromNowOn()

        let firstA = try XCTUnwrap(coordinator.refresh())
        await store.waitForHeldReads(1)
        host.reference = referenceB
        let forB = try XCTUnwrap(coordinator.refresh())
        await store.waitForHeldReads(2)
        host.reference = referenceA
        await store.set(revisions: [revision(1, exposure: 0.1), revision(2, exposure: 0.2)], current: 2)
        let secondA = try XCTUnwrap(coordinator.refresh())
        await store.waitForHeldReads(3)

        await store.releaseRead(2)
        await secondA.value
        await store.releaseRead(0)
        await firstA.value
        await store.releaseRead(1)
        await forB.value

        XCTAssertEqual(coordinator.history.map(\.revision), [1, 2])
        XCTAssertEqual(coordinator.currentRevision, 2)
    }

    func testClearingTheSourceInvalidatesAnInFlightRefresh() async throws {
        let store = FakeStore()
        await store.set(revisions: [revision(1, exposure: 0.1)], current: 1)
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)
        await store.holdReadsFromNowOn()

        let inFlight = try XCTUnwrap(coordinator.refresh())
        await store.waitForHeldReads(1)
        host.reference = nil
        XCTAssertNil(coordinator.refresh())
        host.reference = referenceA
        await store.releaseRead(0)
        await inFlight.value

        XCTAssertTrue(coordinator.history.isEmpty)
        XCTAssertEqual(coordinator.currentRevision, 0)
    }

    func testRefreshOverlappingRestorePublishesTheRestoredPointerWithItsHistory() async throws {
        let store = FakeStore()
        await store.set(revisions: [revision(1, exposure: 0.1), revision(2, exposure: 0.2)], current: 2)
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)
        await coordinator.refresh()?.value
        await store.holdReadsFromNowOn()

        // This read starts before the restore moves the pointer, so it holds the old pair.
        let overlapping = try XCTUnwrap(coordinator.refresh())
        await store.waitForHeldReads(1)
        await coordinator.restore(1)?.value
        await store.waitForHeldReads(2)

        await store.releaseRead(1)
        await waitUntil { coordinator.currentRevision == 1 && coordinator.history.count == 2 }
        await store.releaseRead(0)
        await overlapping.value

        XCTAssertEqual(coordinator.currentRevision, 1, "the pre-restore pointer must not come back")
        XCTAssertEqual(coordinator.history.map(\.revision), [1, 2])
        XCTAssertEqual(host.adopted.count, 1)
    }

    func testRefreshOverlappingSnapshotPublishesTheSnapshotWithUnchangedPointer() async throws {
        let store = FakeStore()
        await store.set(revisions: [revision(1, exposure: 0.1), revision(2, exposure: 0.2)], current: 2)
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)
        await coordinator.refresh()?.value
        await store.armGate()

        let saving = try XCTUnwrap(coordinator.saveSnapshot(named: "Keep"))
        await store.waitUntilGateEntered()
        await store.holdReadsFromNowOn()
        let overlapping = try XCTUnwrap(coordinator.refresh())
        await store.waitForHeldReads(1)
        await store.releaseGate()
        await saving.value
        await store.waitForHeldReads(2)

        await store.releaseRead(1)
        await waitUntil { coordinator.history.count == 3 }
        await store.releaseRead(0)
        await overlapping.value

        XCTAssertEqual(coordinator.history.map(\.revision), [1, 2, 3])
        XCTAssertEqual(coordinator.history.last?.snapshotName, "Keep")
        XCTAssertEqual(coordinator.currentRevision, 2, "a snapshot never moves the pointer")
    }

    func testRestoreIssuedAfterSnapshotWaitsForItAndWins() async throws {
        let store = FakeStore()
        await store.set(revisions: [revision(1, exposure: 0.1), revision(2, exposure: 0.2)], current: 2)
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)
        await coordinator.refresh()?.value
        await store.armGate()

        let saving = try XCTUnwrap(coordinator.saveSnapshot(named: "First"))
        await store.waitUntilGateEntered()
        let restoring = try XCTUnwrap(coordinator.restore(1))
        for _ in 0..<50 { await Task.yield() }
        var calls = await store.calls
        XCTAssertFalse(calls.contains("select"), "the restore waits for the earlier snapshot")

        await store.releaseGate()
        await saving.value
        await restoring.value
        calls = await store.calls
        XCTAssertEqual(calls.filter { $0 != "history" }, ["snapshot", "select"])
        await waitUntil { coordinator.currentRevision == 1 && coordinator.history.count == 3 }
        XCTAssertEqual(host.adopted.count, 1)
    }

    func testSnapshotIssuedAfterRestoreRunsAfterItAndKeepsTheRestoredPointer() async throws {
        let store = FakeStore()
        await store.set(revisions: [revision(1, exposure: 0.1), revision(2, exposure: 0.2)], current: 2)
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)
        await coordinator.refresh()?.value
        host.gateFlush = true

        let restoring = try XCTUnwrap(coordinator.restore(1))
        await host.waitForFlush()
        let saving = try XCTUnwrap(coordinator.saveSnapshot(named: "Later"))
        host.releaseFlush()
        await restoring.value
        await saving.value

        let calls = await store.calls
        XCTAssertEqual(calls.filter { $0 != "history" }, ["select", "snapshot"])
        await waitUntil { coordinator.history.count == 3 && coordinator.currentRevision == 1 }
        XCTAssertEqual(coordinator.history.last?.snapshotName, "Later")
    }

    func testRefreshWithoutActivePhotoAndOnReadFailureClearsState() async throws {
        let store = FakeStore()
        await store.set(revisions: [revision(1, exposure: 0.1)], current: 1)
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)
        await coordinator.refresh()?.value
        XCTAssertEqual(coordinator.currentRevision, 1)

        await store.setFailReads(true)
        await coordinator.refresh()?.value
        XCTAssertTrue(coordinator.history.isEmpty)
        XCTAssertEqual(coordinator.currentRevision, 0)

        await store.setFailReads(false)
        await coordinator.refresh()?.value
        host.reference = nil
        XCTAssertNil(coordinator.refresh())
        XCTAssertTrue(coordinator.history.isEmpty)
    }

    func testRestoreFlushesBeforeSelectingAndAdoptsThePreviousDocument() async throws {
        let store = FakeStore()
        await store.set(revisions: [
            revision(1, exposure: 0.1), revision(2, exposure: 0.2, snapshot: "keep"), revision(3, exposure: 0.3),
        ], current: 3)
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)
        await coordinator.refresh()?.value

        await coordinator.restore(1)?.value

        XCTAssertEqual(Array(host.events.prefix(2)), ["endGrouping", "flush"])
        XCTAssertEqual(host.adopted.count, 1)
        XCTAssertEqual(host.adopted[0].0.light.exposure, 0.1)
        XCTAssertEqual(host.adopted[0].1, EditDocument())
        let calls = await store.calls
        XCTAssertEqual(calls.filter { $0 == "select" }.count, 1)
    }

    func testRestoreUndoRedoTimelineIncludesThePreRestoreDocument() async throws {
        let store = FakeStore()
        let beforeRestore = revision(3, exposure: 0.4).document
        await store.set(
            revisions: [
                revision(1, exposure: 0.1), revision(2, exposure: 0.1, snapshot: "Keep"),
                revision(3, exposure: 0.4),
            ], current: 3)
        let host = Host()
        host.reference = referenceA
        host.document = beforeRestore
        let coordinator = makeCoordinator(store: store, host: host)
        await coordinator.refresh()?.value

        await coordinator.restore(2)?.value

        let restored = try XCTUnwrap(host.adopted.last)
        XCTAssertEqual(restored.0.light.exposure, 0.1)
        XCTAssertEqual(restored.1.light.exposure, 0.4)
    }

    func testRestoreAbortsWithoutSelectingWhenFlushFails() async throws {
        let store = FakeStore()
        await store.set(revisions: [revision(1, exposure: 0.1), revision(2, exposure: 0.2)], current: 2)
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)
        await coordinator.refresh()?.value
        host.flushResult = false

        await coordinator.restore(1)?.value

        let calls = await store.calls
        XCTAssertFalse(calls.contains("select"))
        XCTAssertTrue(host.adopted.isEmpty)
        XCTAssertEqual(coordinator.currentRevision, 2)
    }

    func testRestoreSelectFailureReportsStatusAndKeepsRevision() async throws {
        let store = FakeStore()
        await store.set(revisions: [revision(1, exposure: 0.1), revision(2, exposure: 0.2)], current: 2)
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)
        await coordinator.refresh()?.value
        await store.setFailSelect(true)

        await coordinator.restore(1)?.value

        XCTAssertTrue(host.adopted.isEmpty)
        XCTAssertEqual(coordinator.currentRevision, 2)
        XCTAssertTrue(host.statuses.first?.hasPrefix("Could not navigate edit history") == true)
    }

    func testRestoreIsIgnoredWhenReferenceChangesDuringSelect() async throws {
        let store = FakeStore()
        await store.set(revisions: [revision(1, exposure: 0.1), revision(2, exposure: 0.2)], current: 2)
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)
        await coordinator.refresh()?.value

        let task = coordinator.restore(1)
        host.reference = referenceB
        await task?.value

        let calls = await store.calls
        XCTAssertFalse(calls.contains("select"))
        XCTAssertTrue(host.adopted.isEmpty)
        XCTAssertEqual(coordinator.currentRevision, 2)
    }

    func testRestoreOfUnknownRevisionDoesNothing() async throws {
        let store = FakeStore()
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)

        XCTAssertNil(coordinator.restore(9))
        XCTAssertTrue(host.events.isEmpty)
    }

    func testSnapshotFlushesSavesReportsAndRefreshes() async throws {
        let store = FakeStore()
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)

        await coordinator.saveSnapshot(named: "Final")?.value

        XCTAssertEqual(Array(host.events.prefix(2)), ["endGrouping", "flush"])
        let snapshots = await store.snapshots
        XCTAssertEqual(snapshots, ["Final"])
        XCTAssertEqual(host.statuses, ["Saved snapshot ‘Final’"])
    }

    func testSnapshotWithoutActivePhotoOrFailedFlushWritesNothing() async throws {
        let store = FakeStore()
        let host = Host()
        let coordinator = makeCoordinator(store: store, host: host)
        XCTAssertNil(coordinator.saveSnapshot(named: "x"))

        host.reference = referenceA
        host.flushResult = false
        await coordinator.saveSnapshot(named: "x")?.value
        let snapshots = await store.snapshots
        XCTAssertTrue(snapshots.isEmpty)
        XCTAssertTrue(host.statuses.isEmpty)
    }

    func testFailedSnapshotSaveReportsErrorAndKeepsCurrentEdit() async throws {
        let store = FakeStore()
        await store.setFailSnapshot(true)
        let host = Host()
        host.reference = referenceA
        host.document = EditDocument(light: .init(exposure: 0.42))
        let coordinator = makeCoordinator(store: store, host: host)

        await coordinator.saveSnapshot(named: "Keep")?.value

        XCTAssertEqual(host.document.light.exposure, 0.42)
        XCTAssertEqual(host.statuses.count, 1)
        XCTAssertTrue(host.statuses[0].hasPrefix("Could not save snapshot:"))
        let snapshots = await store.snapshots
        XCTAssertTrue(snapshots.isEmpty)
        XCTAssertEqual(coordinator.failureMessage, host.statuses[0])
        host.reference = nil
        XCTAssertNil(coordinator.failureMessage, "a failure stays with its own photo")
        host.reference = referenceA
        coordinator.dismissFailure()
        XCTAssertNil(coordinator.failureMessage)
    }

    func testFailedFlushRecordsThatTheSnapshotWasNotSaved() async throws {
        let store = FakeStore()
        let host = Host()
        host.reference = referenceA
        host.flushResult = false
        let coordinator = makeCoordinator(store: store, host: host)

        await coordinator.saveSnapshot(named: "Keep")?.value

        XCTAssertEqual(
            coordinator.failureMessage, "Could not save snapshot: pending edits could not be saved")
        XCTAssertTrue(host.statuses.isEmpty, "persistence reports its own status")
        let snapshots = await store.snapshots
        XCTAssertTrue(snapshots.isEmpty)
    }

    func testVirtualCopySavesDocumentThenHandsOffAndReportsFailures() async throws {
        let store = FakeStore()
        let host = Host()
        host.reference = referenceA
        host.document = EditDocument(light: .init(exposure: 0.42))
        let coordinator = makeCoordinator(store: store, host: host)
        let copy = EditHistoryCoordinator.VirtualCopy(
            sourceReference: referenceB, displayName: "Copy", assetID: PortablePhotoAssetID()
        )
        var created: [String] = []

        await coordinator.createVirtualCopy(
            of: referenceA, makeCopy: { copy }, didCreate: { created.append($0.displayName) }
        )?.value
        XCTAssertEqual(created, ["Copy"])
        let savedDocuments = await store.savedDocuments
        let savedSources = await store.savedSources
        XCTAssertEqual(savedDocuments, [host.document], "the active edits are saved onto the copy")
        XCTAssertEqual(savedSources, [referenceB], "the edits target the independent copy identity")
        let copiedFrom = await store.copiedFromSources
        XCTAssertEqual(copiedFrom, [referenceA], "the store is told which photo the copy came from")
        let calls = await store.calls
        XCTAssertEqual(calls.filter { $0 == "copy" }.count, 1)
        XCTAssertEqual(calls.filter { $0 == "save" }.count, 0)

        await coordinator.createVirtualCopy(
            of: referenceA, makeCopy: { throw CocoaError(.fileWriteUnknown) }, didCreate: { _ in
                XCTFail("must not hand off a failed copy")
            }
        )?.value
        XCTAssertTrue(host.statuses.last?.hasPrefix("Could not create virtual copy") == true)
    }

    func testVirtualCopyWhoseEditsCannotBeSavedIsDiscardedAndReported() async throws {
        let store = FakeStore()
        await store.setFailCopy(true)
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)
        let copy = EditHistoryCoordinator.VirtualCopy(
            sourceReference: referenceB, displayName: "Copy", assetID: PortablePhotoAssetID()
        )
        var discarded: [PortablePhotoAssetID] = []

        await coordinator.createVirtualCopy(
            of: referenceA, makeCopy: { copy }, discardCopy: { discarded.append($0.assetID) },
            didCreate: { _ in XCTFail("a copy without its edits must not be handed off") }
        )?.value

        XCTAssertEqual(discarded, [copy.assetID])
        XCTAssertTrue(coordinator.failureMessage?.hasPrefix("Could not create virtual copy") == true)
        XCTAssertEqual(coordinator.failureMessage, host.statuses.last)

        await coordinator.createVirtualCopy(
            of: referenceA, makeCopy: { copy },
            discardCopy: { _ in throw CocoaError(.fileWriteUnknown) }, didCreate: { _ in }
        )?.value
        XCTAssertTrue(coordinator.failureMessage?.contains("remains in the library") == true)
    }

    func testVirtualCopyFailureCanBeRoutedToAnotherSurface() async throws {
        let store = FakeStore()
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)
        var reported: [String] = []

        await coordinator.createVirtualCopy(
            of: referenceA, makeCopy: { throw CocoaError(.fileWriteUnknown) },
            reportFailure: { reported.append($0) }, didCreate: { _ in }
        )?.value
        host.flushResult = false
        await coordinator.createVirtualCopy(
            of: referenceA, makeCopy: { throw CocoaError(.fileWriteUnknown) },
            reportFailure: { reported.append($0) }, didCreate: { _ in }
        )?.value

        XCTAssertEqual(reported.count, 2)
        XCTAssertNil(coordinator.failureMessage, "one failure is not reported twice")
        XCTAssertTrue(host.statuses.isEmpty)

        await coordinator.createVirtualCopy(
            of: referenceA, makeCopy: { throw CocoaError(.fileWriteUnknown) }, didCreate: { _ in }
        )?.value
        XCTAssertEqual(
            coordinator.failureMessage,
            "Could not create virtual copy: pending edits could not be saved")
    }

    func testVirtualCopySkipsCopyCreationWhenStoredEditsCannotBeRead() async throws {
        let store = FakeStore()
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)
        let copy = EditHistoryCoordinator.VirtualCopy(
            sourceReference: referenceB, displayName: "Copy", assetID: PortablePhotoAssetID()
        )
        var makeCopyCalled = false

        await coordinator.createVirtualCopy(
            of: referenceB,
            storedDocument: { throw CocoaError(.fileReadCorruptFile) },
            makeCopy: { makeCopyCalled = true; return copy },
            didCreate: { _ in XCTFail("a failed edit read must not create a virtual copy") }
        )?.value

        XCTAssertFalse(makeCopyCalled)
        let savedDocuments = await store.savedDocuments
        XCTAssertTrue(savedDocuments.isEmpty)
        XCTAssertTrue(host.statuses.last?.hasPrefix("Could not create virtual copy") == true)
    }

    @MainActor
    private final class CopyGate {
        private var entered: CheckedContinuation<Void, Never>?
        private var release: CheckedContinuation<Void, Never>?
        private var didEnter = false

        func pass() async {
            didEnter = true
            entered?.resume()
            entered = nil
            await withCheckedContinuation { release = $0 }
        }

        func waitUntilEntered() async {
            if didEnter { return }
            await withCheckedContinuation { entered = $0 }
        }

        func open() {
            release?.resume()
            release = nil
        }
    }

    func testVirtualCopyKeepsMainActorResponsiveRejectsSecondRequestAndClearsFlag() async throws {
        let store = FakeStore()
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)
        let gate = CopyGate()
        let copy = EditHistoryCoordinator.VirtualCopy(
            sourceReference: referenceB, displayName: "Copy", assetID: PortablePhotoAssetID()
        )
        var created = 0
        let task = coordinator.createVirtualCopy(
            of: referenceA, makeCopy: { await gate.pass(); return copy }, didCreate: { _ in created += 1 }
        )
        XCTAssertNotNil(task)
        XCTAssertTrue(coordinator.isCreatingVirtualCopy)
        await gate.waitUntilEntered()

        let hop = Task { @MainActor in true }
        let responsive = await withTaskGroup(of: Bool.self) { group in
            group.addTask { await hop.value }
            group.addTask { try? await Task.sleep(for: .seconds(2)); return false }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        XCTAssertTrue(responsive, "main actor stays responsive while the copy is in flight")
        XCTAssertNil(coordinator.createVirtualCopy(
            of: referenceA, makeCopy: { copy }, didCreate: { _ in XCTFail("second copy must not start") }
        ))

        gate.open()
        await task?.value
        XCTAssertEqual(created, 1)
        XCTAssertFalse(coordinator.isCreatingVirtualCopy)

        await coordinator.createVirtualCopy(
            of: referenceA, makeCopy: { throw CocoaError(.fileWriteUnknown) }, didCreate: { _ in }
        )?.value
        XCTAssertFalse(coordinator.isCreatingVirtualCopy, "failure clears the in-progress flag")
    }

    func testShutdownDuringVirtualCopySuppressesDidCreate() async throws {
        let store = FakeStore()
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)
        let gate = CopyGate()
        let copy = EditHistoryCoordinator.VirtualCopy(
            sourceReference: referenceB, displayName: "Copy", assetID: PortablePhotoAssetID()
        )
        var created = 0
        XCTAssertNotNil(coordinator.createVirtualCopy(
            of: referenceA, makeCopy: { await gate.pass(); return copy }, didCreate: { _ in created += 1 }
        ))
        await gate.waitUntilEntered()

        let shutdown = Task { await coordinator.shutdown() }
        await Task.yield()
        gate.open()
        await shutdown.value

        XCTAssertEqual(created, 0, "shutdown lets the copy finish but suppresses didCreate")
        XCTAssertFalse(coordinator.isCreatingVirtualCopy)
    }

    func testShutdownSuppressesGatedRefreshPublication() async throws {
        let store = FakeStore()
        await store.set(revisions: [revision(1, exposure: 0.1)], current: 1)
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)
        let changeCount = Counter()
        withObservationTracking {
            _ = coordinator.history
            _ = coordinator.currentRevision
        } onChange: { changeCount.increment() }
        await store.armGate()
        _ = coordinator.refresh()
        await store.waitUntilGateEntered()

        let shutdown = Task { await coordinator.shutdown() }
        await Task.yield()
        XCTAssertNil(coordinator.refresh(), "new work is rejected once shutdown starts")
        await store.releaseGate()
        await shutdown.value

        XCTAssertTrue(coordinator.history.isEmpty)
        XCTAssertEqual(coordinator.currentRevision, 0)
        XCTAssertEqual(changeCount.value, 0)
    }

    func testShutdownDrainsAcceptedSnapshotWithoutPublishing() async throws {
        let store = FakeStore()
        let host = Host()
        host.reference = referenceA
        let coordinator = makeCoordinator(store: store, host: host)
        await store.armGate()
        XCTAssertNotNil(coordinator.saveSnapshot(named: "Keep"))
        await store.waitUntilGateEntered()

        var finished = false
        let shutdown = Task {
            await coordinator.shutdown()
            finished = true
        }
        await Task.yield()
        XCTAssertFalse(finished, "shutdown waits for the accepted write")
        await store.releaseGate()
        await shutdown.value

        let snapshots = await store.snapshots
        XCTAssertEqual(snapshots, ["Keep"], "accepted snapshot is not lost")
        XCTAssertTrue(host.statuses.isEmpty)
        let calls = await store.calls
        XCTAssertEqual(calls.filter { $0 == "history" }.count, 0, "no nested refresh after shutdown")
        await coordinator.shutdown()
        XCTAssertNil(coordinator.saveSnapshot(named: "Late"))
        XCTAssertNil(coordinator.createVirtualCopy(of: referenceA, makeCopy: { throw CocoaError(.fileReadUnknown) }, didCreate: { _ in }))
    }

    func testShutdownDoesNotCancelAcceptedSnapshotWhileItWaitsForFlush() async throws {
        let store = FakeStore()
        let host = Host()
        host.reference = referenceA
        host.gateFlush = true
        let coordinator = makeCoordinator(store: store, host: host)
        XCTAssertNotNil(coordinator.saveSnapshot(named: "Keep"))
        await host.waitForFlush()

        let shutdown = Task { await coordinator.shutdown() }
        await Task.yield()
        host.releaseFlush()
        await shutdown.value

        let snapshots = await store.snapshots
        XCTAssertEqual(snapshots, ["Keep"])
        let calls = await store.calls
        XCTAssertTrue(calls.contains("snapshot"))
        XCTAssertFalse(calls.contains("history"), "shutdown rejects the snapshot's nested refresh")
    }
}
