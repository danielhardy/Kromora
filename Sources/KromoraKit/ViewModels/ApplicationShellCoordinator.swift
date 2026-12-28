import Foundation

/// What the platform tells the shell, as values. The platform root maps its own notifications or
/// scene phases to these, so the shell never names a native event type.
enum ApplicationLifecycleEvent: Sendable, Equatable {
    /// Removable media was mounted or unmounted.
    case mediaVolumesChanged
    /// The application became the one the user is working in.
    case didBecomeActive
    /// The user moved to something else: a transient interruption (a call, the app switcher)
    /// on iOS, losing activation on macOS. Speculative work pauses; mutation admission stays
    /// open because the app may return in seconds.
    case didResignActive
    /// The application entered the background (iOS `didEnterBackground`; macOS has no
    /// suspension and never sends this — its quit path checkpoints instead). Foreground work
    /// admission closes at once, accepted mutations checkpoint under the hook below, and the
    /// writer lease suspends only after that checkpoint succeeds.
    case didEnterBackground
    /// The application is returning to the foreground (iOS `willEnterForeground`, which
    /// precedes `didBecomeActive`). Writer ownership is verified or reacquired before
    /// mutation admission reopens; a failure keeps writes paused with ownership uncertain.
    case willEnterForeground
}

/// The platform's side of the application lifecycle. A platform root supplies one implementation;
/// the shared shell subscribes through it and keeps maintenance admission, refresh sequencing and
/// the drain order.
@MainActor
protocol ApplicationLifecycleObserving: AnyObject {
    /// Whether the application is the one the user is working in right now.
    var isApplicationActive: Bool { get }
    /// Delivers events to `handler` on the main actor until the subscription is cancelled.
    func observe(
        _ handler: @escaping @MainActor (ApplicationLifecycleEvent) -> Void
    ) -> any ApplicationLifecycleSubscription
}

/// A live ``ApplicationLifecycleObserving`` subscription. Cancelling is idempotent and, once it
/// returns, no further event is delivered.
@MainActor
protocol ApplicationLifecycleSubscription: AnyObject {
    func cancel()
}

/// Owns lifecycle events and package maintenance admission. Feature coordinators expose
/// value-oriented refresh hooks; the shell owns the subscription and its cancellation order.
@MainActor
final class ApplicationShellCoordinator {
    private let lifecycle: any ApplicationLifecycleObserving
    private let scheduler: ImageWorkScheduler
    let maintenance: PortablePackageMaintenance
    private let packageURL: URL?
    private var packageLease: PortablePackageLease?
    private let idleDelay: Duration
    private let maintenanceJobID = ImageWorkScheduler.JobID("portable-package-maintenance")
    private var subscription: (any ApplicationLifecycleSubscription)?
    private var mediaRefreshTask: Task<Void, Never>?
    private var maintenanceTriggerTask: Task<Void, Never>?
    private var backgroundTask: Task<Void, Never>?
    private var foregroundTask: Task<Void, Never>?
    /// The generation `foregroundTask` was started for. A foreground task whose generation a
    /// later background event advanced is superseded: a newer foreground return must start its
    /// own verification instead of sharing it.
    private var foregroundTaskGeneration = 0
    /// True only while the foreground hook is inside its lease operation. A foreground task
    /// still waiting for a background checkpoint must not be awaited by that checkpoint.
    private var isForegroundLeaseOperationRunning = false
    /// Bumped when a background or foreground sequence starts, so a sequence superseded by a
    /// newer lifecycle event cannot reopen admission the newer event closed (or vice versa).
    private var phaseGeneration = 0
    private var isShuttingDown = false
    private var isLibraryReplacementInProgress = false
    private var replacementWasBackgrounded = false

    /// The app is backgrounded: foreground admission is closed and stays closed until a
    /// foreground return verifies writer ownership.
    private(set) var isBackgrounded = false
    /// The last foreground ownership verification failed (lease lost, taken by a conflicting
    /// writer, or storage unavailable). Writes stay paused — acknowledged data is untouched —
    /// until a later foreground return verifies ownership again.
    private(set) var isWriteAdmissionPausedForUncertainOwnership = false

    /// Whether new foreground mutation work may be admitted. The synchronous checkpoint drain
    /// that runs while backgrounding is not admission: the background hook owns that ordering.
    var isMutationAdmissionOpen: Bool {
        !isBackgrounded && !isWriteAdmissionPausedForUncertainOwnership
            && !isShuttingDown && !isLibraryReplacementInProgress
    }

    var onMediaChanged: (@MainActor () -> Void)?
    var onApplicationActivated: (@MainActor () -> Void)?
    var onApplicationDeactivated: (@MainActor () -> Void)?
    /// Runs synchronously on backgrounding and on the foreground return, for running jobs.
    var onBackgrounded: (@MainActor () -> Void)?
    var onForegrounded: (@MainActor () -> Void)?
    /// Runs after admission closes on backgrounding: checkpoint accepted mutations (and
    /// navigation hints), then suspend the writer lease. Returns whether the checkpoint
    /// drained; `false` leaves the lease held so the foreground return only has to renew it.
    var onCheckpointForBackground: (@MainActor () async -> Bool)?
    /// Runs on every foreground return, before admission reopens: verify or reacquire writer
    /// ownership. `false` keeps writes paused for uncertain ownership. A missing library
    /// (nothing to own) answers `true`.
    var onEnteringForeground: (@MainActor () async -> Bool)?

    init(
        lifecycle: any ApplicationLifecycleObserving,
        scheduler: ImageWorkScheduler,
        maintenance: PortablePackageMaintenance,
        packageURL: URL?,
        packageLease: PortablePackageLease?,
        idleDelay: Duration
    ) {
        self.lifecycle = lifecycle
        self.scheduler = scheduler
        self.maintenance = maintenance
        self.packageURL = packageURL
        self.packageLease = packageLease
        self.idleDelay = idleDelay
    }

    /// Whether the application is the one the user is working in right now.
    var isApplicationActive: Bool { lifecycle.isApplicationActive }

    /// Supplies the package lease to a shell composed before the package was open.
    func bind(packageLease: PortablePackageLease) { self.packageLease = packageLease }

    func start() {
        guard subscription == nil, !isShuttingDown else { return }
        subscription = lifecycle.observe { [weak self] event in self?.handle(event) }
    }

    /// Whether the application was backgrounded when this shell was last drained for a library
    /// replacement. The replacement composition root reads it so a backgrounding that arrived
    /// while no shell was running lifecycle work is not skipped.
    var isBackgroundedForLibraryReplacement: Bool { replacementWasBackgrounded }

    /// Closes mutation admission and suspends lifecycle sequencing while this composition root is
    /// drained. Events are still observed, but only the latest foreground/background phase is
    /// recorded: no checkpoint, lease suspension or verification starts against a package that
    /// is being released. A cancelled replacement replays a phase change that arrived meanwhile;
    /// a completed replacement shuts this shell down and hands the phase to its successor.
    func beginLibraryReplacement() {
        guard !isShuttingDown, !isLibraryReplacementInProgress else { return }
        replacementWasBackgrounded = isBackgrounded
        isLibraryReplacementInProgress = true
        phaseGeneration += 1
    }

    func cancelLibraryReplacement() {
        guard isLibraryReplacementInProgress, !isShuttingDown else { return }
        isLibraryReplacementInProgress = false
        guard replacementWasBackgrounded != isBackgrounded else { return }
        if replacementWasBackgrounded {
            beginBackgroundCheckpoint()
        } else {
            beginForegroundVerification()
        }
    }

    /// Starts the background checkpoint for a shell composed while the application entered the
    /// background during a library replacement.
    func adoptBackgroundedPhase() { beginBackgroundCheckpoint() }

    private func handle(_ event: ApplicationLifecycleEvent) {
        if isLibraryReplacementInProgress {
            switch event {
            case .didEnterBackground: replacementWasBackgrounded = true
            case .willEnterForeground, .didBecomeActive: replacementWasBackgrounded = false
            case .mediaVolumesChanged, .didResignActive: break
            }
            return
        }
        switch event {
        case .mediaVolumesChanged:
            scheduleMediaRefresh()
        case .didBecomeActive:
            scheduleMediaRefresh()
            // Foreground verification runs before the maintenance trigger below can admit
            // work against an unverified lease; `scheduleMaintenance` re-checks admission.
            beginForegroundVerification()
            scheduleMaintenance()
            onApplicationActivated?()
        case .didResignActive:
            guard !isShuttingDown else { return }
            onApplicationDeactivated?()
        case .didEnterBackground:
            beginBackgroundCheckpoint()
        case .willEnterForeground:
            beginForegroundVerification()
        }
    }

    /// Closes admission, cancels speculative triggers, and checkpoints accepted work. The
    /// lease suspend inside the hook runs only after the checkpoint drains, so no accepted
    /// mutation is ever in flight against a released lease.
    private func beginBackgroundCheckpoint() {
        guard !isShuttingDown else { return }
        // Admission closes synchronously even when a checkpoint from an earlier backgrounding
        // is still draining; that drain checkpoints the same accepted work.
        isBackgrounded = true
        onBackgrounded?()
        // Supersedes any in-flight foreground verification: its result must not reopen
        // admission this backgrounding just closed.
        phaseGeneration &+= 1
        let foregroundOperation = isForegroundLeaseOperationRunning ? foregroundTask : nil
        guard backgroundTask == nil else { return }
        mediaRefreshTask?.cancel()
        mediaRefreshTask = nil
        maintenanceTriggerTask?.cancel()
        maintenanceTriggerTask = nil
        backgroundTask = Task { [weak self] in
            guard let self else { return }
            // A foreground verification may already be inside its lease operation. Let it
            // settle before checkpointing and suspending, but never allow its stale result
            // to reopen admission (the generation was advanced above).
            await foregroundOperation?.value
            _ = await self.onCheckpointForBackground?() ?? true
            // A foreground return during the checkpoint owns the phase now; its verification
            // awaited this task, so the lease state it checks is already settled.
            self.backgroundTask = nil
        }
    }

    /// Verifies writer ownership on a foreground return. Admission stays closed while the
    /// check runs and reopens only on success; on failure it stays closed with writes
    /// paused, and the next foreground event retries. Concurrent foreground events
    /// (`willEnterForeground`, then `didBecomeActive`) share the one running check.
    private func beginForegroundVerification() {
        guard !isShuttingDown else { return }
        // Share a running check only while no background event has superseded it; a stale one
        // will exit without reopening admission, so it cannot answer this foreground return.
        if foregroundTask != nil, foregroundTaskGeneration == phaseGeneration { return }
        isBackgrounded = false
        onForegrounded?()
        isWriteAdmissionPausedForUncertainOwnership = true
        phaseGeneration &+= 1
        let generation = phaseGeneration
        foregroundTaskGeneration = generation
        foregroundTask = Task { [weak self] in
            guard let self else { return }
            // A background checkpoint still draining owns the lease transition: let it settle
            // (checkpoint, then suspend) before verifying, never against a half-suspended lease.
            await self.backgroundTask?.value
            guard !self.isShuttingDown, self.phaseGeneration == generation else {
                if self.foregroundTaskGeneration == generation { self.foregroundTask = nil }
                return
            }
            self.isForegroundLeaseOperationRunning = true
            let verified = await self.onEnteringForeground?() ?? true
            self.isForegroundLeaseOperationRunning = false
            // A newer foreground return may already own `foregroundTask`; leave it alone.
            if self.foregroundTaskGeneration == generation { self.foregroundTask = nil }
            guard !self.isShuttingDown, self.phaseGeneration == generation else { return }
            self.isWriteAdmissionPausedForUncertainOwnership = !verified
            if verified { self.scheduleMaintenance() }
        }
    }

    private func scheduleMediaRefresh() {
        guard !isShuttingDown else { return }
        mediaRefreshTask?.cancel()
        mediaRefreshTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
            guard !Task.isCancelled, let self, !self.isShuttingDown else { return }
            self.onMediaChanged?()
        }
    }

    func scheduleMaintenance() {
        guard isMutationAdmissionOpen,
            let packageURL,
            FileManager.default.fileExists(
                atPath: packageURL.appendingPathComponent("manifest.json").path
            ),
            !scheduler.contains(maintenanceJobID)
        else { return }
        maintenanceTriggerTask?.cancel()
        maintenanceTriggerTask = Task { [weak self] in
            guard let self else { return }
            do { try await Task.sleep(for: self.idleDelay) } catch { return }
            guard !Task.isCancelled, !self.isShuttingDown,
                let packageURL = self.packageURL,
                !self.scheduler.contains(self.maintenanceJobID)
            else { return }
            _ = self.maintenance.enqueue(
                packageURL: packageURL, lease: self.packageLease, id: self.maintenanceJobID
            )
        }
    }

    func shutdown() async {
        guard !isShuttingDown else { return }
        isShuttingDown = true
        mediaRefreshTask?.cancel()
        maintenanceTriggerTask?.cancel()
        let tasks = [mediaRefreshTask, maintenanceTriggerTask]
        mediaRefreshTask = nil
        maintenanceTriggerTask = nil
        subscription?.cancel()
        subscription = nil
        maintenance.shutdown()
        for task in tasks { await task?.value }
        // A lifecycle sequence already running (a background checkpoint or a foreground
        // verification) finishes before the shell reports itself down: its flush is the
        // bounded drain that makes the following lease release safe.
        await backgroundTask?.value
        backgroundTask = nil
        await foregroundTask?.value
        foregroundTask = nil
    }
}
