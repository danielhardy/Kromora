import Foundation

/// What the platform tells the shell, as values. The platform root maps its own notifications or
/// scene phases to these, so the shell never names a native event type.
enum ApplicationLifecycleEvent: Sendable, Equatable {
    /// Removable media was mounted or unmounted.
    case mediaVolumesChanged
    /// The application became the one the user is working in.
    case didBecomeActive
    /// The user moved to something else.
    case didResignActive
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
    private var isShuttingDown = false

    var onMediaChanged: (@MainActor () -> Void)?
    var onApplicationActivated: (@MainActor () -> Void)?
    var onApplicationDeactivated: (@MainActor () -> Void)?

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

    private func handle(_ event: ApplicationLifecycleEvent) {
        switch event {
        case .mediaVolumesChanged:
            scheduleMediaRefresh()
        case .didBecomeActive:
            scheduleMediaRefresh()
            scheduleMaintenance()
            onApplicationActivated?()
        case .didResignActive:
            guard !isShuttingDown else { return }
            onApplicationDeactivated?()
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
        guard !isShuttingDown,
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
    }
}
