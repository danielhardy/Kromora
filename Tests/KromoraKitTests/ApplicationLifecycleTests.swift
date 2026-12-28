import Foundation
import XCTest

@testable import KromoraKit

/// KRMA-1324 (P2-13): scene lifecycle wiring in the shared shell. A fake lifecycle delivers
/// the same platform-neutral events the AppKit and UIKit adapters produce, so admission,
/// checkpoint ordering and foreground revalidation are pinned without a host process.
/// Actual iOS suspension/termination semantics remain the physical B5-03 qualification.
@MainActor
final class ApplicationLifecycleTests: TempDirectoryTestCase {

    private final class FakeLifecycle: ApplicationLifecycleObserving {
        var isApplicationActive = true
        private var handler: (@MainActor (ApplicationLifecycleEvent) -> Void)?

        func observe(
            _ handler: @escaping @MainActor (ApplicationLifecycleEvent) -> Void
        ) -> any ApplicationLifecycleSubscription {
            self.handler = handler
            return Subscription { [weak self] in self?.handler = nil }
        }

        func send(_ event: ApplicationLifecycleEvent) { handler?(event) }

        private final class Subscription: ApplicationLifecycleSubscription {
            private let onCancel: () -> Void
            init(onCancel: @escaping () -> Void) { self.onCancel = onCancel }
            func cancel() { onCancel() }
        }
    }

    private actor Gate {
        private var isOpen = false
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            guard !isOpen else { return }
            await withCheckedContinuation { waiters.append($0) }
        }

        func open() {
            isOpen = true
            let waiting = waiters
            waiters.removeAll()
            for waiter in waiting { waiter.resume() }
        }
    }

    private struct Harness {
        let lifecycle: FakeLifecycle
        let scheduler: ImageWorkScheduler
        let coordinator: ApplicationShellCoordinator
    }

    private func makeCoordinator(packageURL: URL? = nil) -> Harness {
        let lifecycle = FakeLifecycle()
        let scheduler = ImageWorkScheduler()
        let coordinator = ApplicationShellCoordinator(
            lifecycle: lifecycle,
            scheduler: scheduler,
            maintenance: PortablePackageMaintenance(scheduler: scheduler),
            packageURL: packageURL,
            packageLease: nil,
            idleDelay: .milliseconds(10)
        )
        coordinator.start()
        return Harness(lifecycle: lifecycle, scheduler: scheduler, coordinator: coordinator)
    }

    private func waitUntil(
        _ description: String,
        timeout: Duration = .seconds(5),
        _ condition: @escaping @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline {
                throw TestSynchronizationError.timedOut(description, "condition did not settle")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func testRunningJobsHearBackgroundAndForegroundSynchronously() async throws {
        let harness = makeCoordinator()
        var events: [String] = []
        harness.coordinator.onBackgrounded = { events.append("background") }
        harness.coordinator.onForegrounded = { events.append("foreground") }

        harness.lifecycle.send(.didResignActive)
        XCTAssertEqual(events, [])
        harness.lifecycle.send(.didEnterBackground)
        XCTAssertEqual(events, ["background"])
        harness.lifecycle.send(.willEnterForeground)
        XCTAssertEqual(events, ["background", "foreground"])
        await harness.coordinator.shutdown()
    }

    func testBackgroundClosesAdmissionRunsCheckpointThenForegroundReopensAfterVerification()
        async throws
    {
        let harness = makeCoordinator()
        var order: [String] = []
        harness.coordinator.onCheckpointForBackground = {
            order.append("checkpoint")
            return true
        }
        harness.coordinator.onEnteringForeground = {
            order.append("verify")
            return true
        }
        XCTAssertTrue(harness.coordinator.isMutationAdmissionOpen)

        harness.lifecycle.send(.didEnterBackground)
        XCTAssertFalse(
            harness.coordinator.isMutationAdmissionOpen,
            "admission closes synchronously on backgrounding, before the checkpoint runs")
        try await waitUntil("background checkpoint") { order == ["checkpoint"] }

        harness.lifecycle.send(.willEnterForeground)
        try await waitUntil("foreground verification") { order == ["checkpoint", "verify"] }
        try await waitUntil("admission reopened") { harness.coordinator.isMutationAdmissionOpen }
        await harness.coordinator.shutdown()
    }

    func testLibraryReplacementClosesAdmissionAndRunsNoLifecycleWorkWhileDrained() async throws {
        let harness = makeCoordinator()
        var order: [String] = []
        harness.coordinator.onCheckpointForBackground = { order.append("checkpoint"); return true }
        harness.coordinator.onEnteringForeground = { order.append("verify"); return true }

        harness.coordinator.beginLibraryReplacement()
        XCTAssertFalse(harness.coordinator.isMutationAdmissionOpen)
        harness.lifecycle.send(.didEnterBackground)
        harness.lifecycle.send(.willEnterForeground)
        harness.lifecycle.send(.didEnterBackground)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(order, [], "a drained shell never suspends or reacquires the old lease")
        XCTAssertTrue(harness.coordinator.isBackgroundedForLibraryReplacement)

        harness.coordinator.cancelLibraryReplacement()
        try await waitUntil("deferred background checkpoint") { order == ["checkpoint"] }
        XCTAssertFalse(harness.coordinator.isMutationAdmissionOpen)
        await harness.coordinator.shutdown()
    }

    func testCancelledLibraryReplacementReplaysAForegroundReturnThatArrivedMeanwhile() async throws {
        let harness = makeCoordinator()
        var order: [String] = []
        harness.coordinator.onCheckpointForBackground = { order.append("checkpoint"); return true }
        harness.coordinator.onEnteringForeground = { order.append("verify"); return true }
        harness.lifecycle.send(.didEnterBackground)
        try await waitUntil("checkpoint") { order == ["checkpoint"] }

        harness.coordinator.beginLibraryReplacement()
        harness.lifecycle.send(.willEnterForeground)
        XCTAssertEqual(order, ["checkpoint"])
        harness.coordinator.cancelLibraryReplacement()

        try await waitUntil("foreground verification") { order == ["checkpoint", "verify"] }
        try await waitUntil("admission reopened") { harness.coordinator.isMutationAdmissionOpen }
        await harness.coordinator.shutdown()
    }

    func testCancelledLibraryReplacementWhileBackgroundedKeepsObservingLifecycle() async throws {
        let harness = makeCoordinator()
        var verifyCalls = 0
        harness.coordinator.onCheckpointForBackground = { true }
        harness.coordinator.onEnteringForeground = { verifyCalls += 1; return true }
        harness.lifecycle.send(.didEnterBackground)
        harness.coordinator.beginLibraryReplacement()
        harness.coordinator.cancelLibraryReplacement()

        harness.lifecycle.send(.willEnterForeground)
        try await waitUntil("foreground verification") { verifyCalls >= 1 }
        try await waitUntil("admission reopened") { harness.coordinator.isMutationAdmissionOpen }
        await harness.coordinator.shutdown()
    }

    func testFailedForegroundVerificationKeepsWritesPausedUntilARetrySucceeds() async throws {
        let harness = makeCoordinator()
        var verdicts = [false, true]
        var verifyCalls = 0
        harness.coordinator.onCheckpointForBackground = { true }
        harness.coordinator.onEnteringForeground = {
            verifyCalls += 1
            return verdicts.isEmpty ? true : verdicts.removeFirst()
        }

        harness.lifecycle.send(.didEnterBackground)
        harness.lifecycle.send(.willEnterForeground)
        try await waitUntil("first verification failed and recorded") {
            verifyCalls == 1 && harness.coordinator.isWriteAdmissionPausedForUncertainOwnership
        }
        XCTAssertFalse(harness.coordinator.isMutationAdmissionOpen)
        XCTAssertFalse(
            harness.coordinator.isBackgrounded, "the app is foreground, writes are paused")

        harness.lifecycle.send(.didBecomeActive)
        try await waitUntil("retry reopens admission") {
            harness.coordinator.isMutationAdmissionOpen
        }
        await harness.coordinator.shutdown()
    }

    func testResignActiveIsTransientAndDoesNotCloseAdmission() async throws {
        let harness = makeCoordinator()
        var deactivated = 0
        harness.coordinator.onApplicationDeactivated = { deactivated += 1 }
        harness.lifecycle.send(.didResignActive)
        XCTAssertEqual(deactivated, 1)
        XCTAssertTrue(harness.coordinator.isMutationAdmissionOpen)
        XCTAssertFalse(harness.coordinator.isBackgrounded)
        await harness.coordinator.shutdown()
    }

    func testMaintenanceIsNotAdmittedWhileBackgroundedOrPaused() async throws {
        let packageURL = tempDirectory.appendingPathComponent("lifecycle-package")
        _ = try PortableLibraryPackage.create(at: packageURL)
        let harness = makeCoordinator(packageURL: packageURL)
        harness.coordinator.onCheckpointForBackground = { true }

        harness.lifecycle.send(.didEnterBackground)
        harness.coordinator.scheduleMaintenance()
        try await Task.sleep(for: .milliseconds(100))
        let maintenanceID = ImageWorkScheduler.JobID("portable-package-maintenance")
        XCTAssertFalse(
            harness.scheduler.admissionLog.contains { $0.id == maintenanceID },
            "no package maintenance is admitted against a backgrounded lease")

        harness.coordinator.onEnteringForeground = { false }
        harness.lifecycle.send(.willEnterForeground)
        try await waitUntil("paused") {
            harness.coordinator.isWriteAdmissionPausedForUncertainOwnership
        }
        harness.coordinator.scheduleMaintenance()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(
            harness.scheduler.admissionLog.contains { $0.id == maintenanceID },
            "uncertain ownership admits no maintenance either")
        await harness.coordinator.shutdown()
    }

    func testForegroundVerificationWaitsForAnInFlightBackgroundCheckpoint() async throws {
        let harness = makeCoordinator()
        let gate = Gate()
        var order: [String] = []
        harness.coordinator.onCheckpointForBackground = {
            await gate.wait()
            order.append("checkpoint-drained")
            return true
        }
        harness.coordinator.onEnteringForeground = {
            order.append("verify")
            return true
        }

        harness.lifecycle.send(.didEnterBackground)
        harness.lifecycle.send(.willEnterForeground)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(order, [], "verification must not run against a half-checkpointed lease")

        await gate.open()
        try await waitUntil("checkpoint then verify") {
            order == ["checkpoint-drained", "verify"]
        }
        try await waitUntil("admission reopened") { harness.coordinator.isMutationAdmissionOpen }
        await harness.coordinator.shutdown()
    }

    func testSecondBackgroundInvalidatesForegroundWaitingOnDrainingCheckpoint() async throws {
        let harness = makeCoordinator()
        let gate = Gate()
        var checkpointCalls = 0
        var verificationCalls = 0
        var leaseSuspended = false
        harness.coordinator.onCheckpointForBackground = {
            checkpointCalls += 1
            await gate.wait()
            leaseSuspended = true
            return true
        }
        harness.coordinator.onEnteringForeground = {
            verificationCalls += 1
            leaseSuspended = false
            return true
        }

        harness.lifecycle.send(.didEnterBackground)
        harness.lifecycle.send(.willEnterForeground)
        harness.lifecycle.send(.didEnterBackground)
        XCTAssertTrue(harness.coordinator.isBackgrounded)
        await gate.open()
        try await waitUntil("superseded foreground settles") {
            checkpointCalls == 1 && verificationCalls == 0
                && harness.coordinator.isBackgrounded
                && leaseSuspended
                && !harness.coordinator.isMutationAdmissionOpen
        }
        XCTAssertEqual(verificationCalls, 0)
        await harness.coordinator.shutdown()
    }

    func testForegroundAfterSupersededForegroundStillVerifiesAndReopens() async throws {
        let harness = makeCoordinator()
        let gate = Gate()
        var verificationCalls = 0
        harness.coordinator.onCheckpointForBackground = {
            await gate.wait()
            return true
        }
        harness.coordinator.onEnteringForeground = {
            verificationCalls += 1
            return true
        }

        harness.lifecycle.send(.didEnterBackground)
        harness.lifecycle.send(.willEnterForeground)
        harness.lifecycle.send(.didEnterBackground)
        harness.lifecycle.send(.willEnterForeground)
        harness.lifecycle.send(.didBecomeActive)
        await gate.open()
        try await waitUntil("final foreground verifies") { verificationCalls == 1 }
        try await waitUntil("admission reopens") { harness.coordinator.isMutationAdmissionOpen }
        XCTAssertFalse(harness.coordinator.isBackgrounded)
        await harness.coordinator.shutdown()
    }

    func testForegroundAfterBackgroundDuringVerificationVerifiesAgainWithoutOverlap() async throws {
        let harness = makeCoordinator()
        let gate = Gate()
        var verifying = false
        var overlapDetected = false
        var checkpointCalls = 0
        var verificationCalls = 0
        harness.coordinator.onEnteringForeground = {
            verificationCalls += 1
            overlapDetected = overlapDetected || verifying
            verifying = true
            if verificationCalls == 1 { await gate.wait() }
            verifying = false
            return true
        }
        harness.coordinator.onCheckpointForBackground = {
            checkpointCalls += 1
            overlapDetected = overlapDetected || verifying
            return true
        }

        harness.lifecycle.send(.willEnterForeground)
        try await waitUntil("first verification started") { verifying }
        harness.lifecycle.send(.didEnterBackground)
        harness.lifecycle.send(.willEnterForeground)
        await gate.open()
        try await waitUntil("second verification completes") {
            verificationCalls == 2 && !verifying && harness.coordinator.isMutationAdmissionOpen
        }
        XCTAssertEqual(checkpointCalls, 1)
        XCTAssertFalse(harness.coordinator.isBackgrounded)
        XCTAssertFalse(overlapDetected, "lease verification and suspension must not overlap")
        await harness.coordinator.shutdown()
    }

    func testBackgroundDuringForegroundVerificationWaitsThenCheckpointsAndSuspends() async throws {
        let harness = makeCoordinator()
        let gate = Gate()
        var verifying = false
        var overlapDetected = false
        var checkpointCalls = 0
        var leaseSuspended = false
        harness.coordinator.onEnteringForeground = {
            verifying = true
            await gate.wait()
            verifying = false
            leaseSuspended = false
            return true
        }
        harness.coordinator.onCheckpointForBackground = {
            checkpointCalls += 1
            overlapDetected = overlapDetected || verifying
            leaseSuspended = true
            return true
        }

        harness.lifecycle.send(.willEnterForeground)
        try await waitUntil("foreground verification started") { verifying }
        harness.lifecycle.send(.didEnterBackground)
        await gate.open()
        try await waitUntil("background checkpoint follows verification") {
            checkpointCalls == 1 && !verifying && harness.coordinator.isBackgrounded
                && leaseSuspended
        }
        XCTAssertTrue(harness.coordinator.isBackgrounded)
        XCTAssertFalse(harness.coordinator.isMutationAdmissionOpen)
        XCTAssertTrue(leaseSuspended)
        XCTAssertFalse(overlapDetected, "lease verification and suspension must not overlap")
        await harness.coordinator.shutdown()
    }

    func testShutdownWaitsForTheBackgroundCheckpoint() async throws {
        let harness = makeCoordinator()
        let gate = Gate()
        var checkpointFinished = false
        harness.coordinator.onCheckpointForBackground = {
            await gate.wait()
            checkpointFinished = true
            return true
        }
        harness.lifecycle.send(.didEnterBackground)

        let shuttingDown = Task { @MainActor in await harness.coordinator.shutdown() }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertFalse(checkpointFinished)
        await gate.open()
        await shuttingDown.value
        XCTAssertTrue(
            checkpointFinished, "shutdown returns only after the checkpoint drain settled")
    }

    func testLifecycleCoordinatorCheckpointFailureFlushesHintsButKeepsLeaseHeld() async throws {
        let container = makeEditPackageFixture()
        let persistence = EditPersistenceCoordinator(
            store: container.store(), waitForCheckpoint: {})
        let coordinator = LibraryLifecycleCoordinator(persistence: persistence)
        var order: [String] = []
        var suspended = false
        coordinator.flushLaunchHints = { order.append("hints") }
        coordinator.flushPendingWrites = {
            order.append("flush")
            return .failure("disk full")
        }
        coordinator.suspendLeaseForBackground = {
            suspended = true
            order.append("suspend")
        }
        var failureSurfaced: PersistenceFlushResult?
        coordinator.onCheckpointFailure = { failureSurfaced = $0 }

        let checkpointed = await coordinator.checkpointForBackground()
        XCTAssertFalse(checkpointed)
        XCTAssertEqual(
            order, ["hints", "flush"],
            "hints flush first, lease never suspends behind a failed drain")
        XCTAssertFalse(suspended)
        XCTAssertTrue(
            persistence.isMutationAdmissionSuspended, "admission still closes while backgrounded")
        XCTAssertEqual(failureSurfaced, .failure("disk full"))
    }

    func testLifecycleCoordinatorForegroundFailurePausesAndSuccessRetriesRetainedEdit() async throws
    {
        let url = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "lifecycle-retry.png", in: tempDirectory)
        let container = makeEditPackageFixture()
        try container.register(url)
        let reference = EditSourceReference(assetID: .file(url), url: url)
        let persistence = EditPersistenceCoordinator(
            store: container.store(), waitForCheckpoint: {})
        let coordinator = LibraryLifecycleCoordinator(persistence: persistence)
        coordinator.flushPendingWrites = { await persistence.flush() }
        let verified = false
        coordinator.verifyLeaseForForeground = { verified }
        var pauseSurfaced = false
        coordinator.onWritePause = { pauseSurfaced = true }
        coordinator.onForegroundVerified = {}

        persistence.isMutationAdmissionSuspended = true
        persistence.enqueue(
            EditDocument(adjustments: [.exposure(ev: 0.5)]), for: reference, reportsStatus: true)
        let refused = await coordinator.enterForeground()
        XCTAssertFalse(refused)
        XCTAssertTrue(pauseSurfaced)
        XCTAssertTrue(persistence.isMutationAdmissionSuspended)
        XCTAssertEqual(persistence.state(for: reference.assetID), .pending)

        // Reassign rather than mutate the captured `verified`: the iOS build rejects
        // mutating a variable the stored verification closure captured.
        coordinator.verifyLeaseForForeground = { true }
        let reopened = await coordinator.enterForeground()
        XCTAssertTrue(reopened)
        XCTAssertFalse(persistence.isMutationAdmissionSuspended)
        try await waitUntil("retained edit acknowledged after reopening") {
            persistence.state(for: reference.assetID) == .acknowledged
        }
    }

    /// Suspended admission retains the accepted snapshot without persisting an intent or a
    /// revision; reopening admission drains it exactly once (KRMA-1320 state machine).
    func testEditPersistenceSuspendedAdmissionRetainsEditUntilReopened() async throws {
        let url = try Fixtures.writeGradientPNG(
            width: 32, height: 24, named: "suspended-admission.png", in: tempDirectory)
        let container = makeEditPackageFixture()
        try container.register(url)
        let reference = EditSourceReference(assetID: .file(url), url: url)
        let coordinator = EditPersistenceCoordinator(
            store: container.store(), waitForCheckpoint: {})
        let document = EditDocument(adjustments: [.exposure(ev: 0.5)])

        coordinator.isMutationAdmissionSuspended = true
        coordinator.enqueue(document, for: reference, reportsStatus: true)
        let suspendedResult = await coordinator.flush()
        XCTAssertEqual(suspendedResult.succeeded, false)
        XCTAssertEqual(coordinator.state(for: reference.assetID), .pending)
        let intentURL = EditPersistenceIntents.fileURL(
            for: reference.portableAssetID, in: container.package.rootURL)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: intentURL.path),
            "suspended admission persists no intent and attempts no save")
        let before = await container.store().load(for: reference)
        XCTAssertNotEqual(before.document, document, "nothing was written while suspended")

        coordinator.isMutationAdmissionSuspended = false
        let reopenedResult = await coordinator.flush()
        XCTAssertEqual(reopenedResult, .success)
        XCTAssertEqual(coordinator.state(for: reference.assetID), .acknowledged)
        let after = await container.store().load(for: reference)
        XCTAssertEqual(after.document, document)
    }
}

#if os(macOS)
    extension ApplicationLifecycleTests {
        /// End-to-end wiring: the fake lifecycle drives the real model's shell, coordinator and
        /// session — backgrounding checkpoints and suspends, foregrounding verifies and reopens.
        func testAppViewModelBackgroundSuspendsAndForegroundReopens() async throws {
            let lifecycle = FakeLifecycle()
            let packageURL = tempDirectory.appendingPathComponent("AVMLifecycle.kromoralibrary")
            let viewModel = makeAppViewModel(portablePackageURL: packageURL, lifecycle: lifecycle)
            try await waitUntil("library bound") { viewModel.portableLibrary != nil }

            lifecycle.send(.didEnterBackground)
            try await waitUntil("background checkpoint suspended admission") {
                viewModel.persistence.isMutationAdmissionSuspended
            }
            XCTAssertTrue(viewModel.portableLibrary?.isWriteAdmissionPaused == true)
            XCTAssertFalse(viewModel.applicationShell.isMutationAdmissionOpen)

            lifecycle.send(.willEnterForeground)
            try await waitUntil("foreground verification reopened admission") {
                viewModel.applicationShell.isMutationAdmissionOpen
            }
            XCTAssertFalse(viewModel.persistence.isMutationAdmissionSuspended)
            XCTAssertTrue(viewModel.portableLibrary?.isWriteAdmissionPaused == false)
        }
    }
#endif
