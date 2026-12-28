import Foundation

/// What a user-started job tells the system when it asks to outlive the foreground.
struct ContinuedProcessingRequest: Equatable, Sendable {
    var title: String
    var itemCount: Int
}

/// The platform's continued-processing facility (iOS `BGContinuedProcessingTask`).
@MainActor
protocol ContinuedProcessingScheduling: AnyObject {
    /// The system offers continued processing here.
    var isSupported: Bool { get }
    /// A grant may use the GPU, which rendering needs.
    var supportsGPU: Bool { get }
    /// Nil when the system declines. `onExpiration` runs when it takes the time back.
    func submit(
        _ request: ContinuedProcessingRequest,
        onExpiration: @escaping @MainActor () -> Void
    ) -> (any ContinuedProcessingGrant)?
}

/// Background time the system granted to one job.
@MainActor
protocol ContinuedProcessingGrant: AnyObject {
    /// The system expires work that appears stalled, so every finished item is reported.
    func report(completed: Int, total: Int)
    /// Returns the grant. Called exactly once, including after expiration.
    func finish(success: Bool)
}

enum BackgroundContinuationPolicy {
    /// Off until hardware qualification (B5-02/B5-03, KRMA-1373/1374). Foreground resume ships.
    static let isEnabledByDefault = false
}

/// Admits export jobs to background execution. Without a grant, a backgrounded job holds at its
/// next item and continues on the foreground return. It records nothing itself: the job's ledger
/// receipts stay the only durable state, so a process killed while held resumes from them.
@MainActor
final class BackgroundJobCoordinator {
    private let scheduler: (any ContinuedProcessingScheduling)?
    private let isContinuationEnabled: Bool
    private(set) var isBackgrounded = false
    private var jobs: [UUID: BackgroundJob] = [:]

    init(
        scheduler: (any ContinuedProcessingScheduling)? = nil,
        isContinuationEnabled: Bool = BackgroundContinuationPolicy.isEnabledByDefault
    ) {
        self.scheduler = scheduler
        self.isContinuationEnabled = isContinuationEnabled
    }

    /// Takes ownership of one accepted job until its `finish(success:)`.
    func begin(_ request: ContinuedProcessingRequest) -> BackgroundJob {
        let job = BackgroundJob(owner: self, itemCount: request.itemCount)
        jobs[job.id] = job
        if isContinuationEnabled, let scheduler, scheduler.isSupported, scheduler.supportsGPU {
            job.grant = scheduler.submit(request) { [weak job] in job?.expire() }
        }
        return job
    }

    func didEnterBackground() {
        guard !isBackgrounded else { return }
        isBackgrounded = true
        for job in jobs.values where job.grant == nil { job.interruptions += 1 }
    }

    func willEnterForeground() {
        guard isBackgrounded else { return }
        isBackgrounded = false
        for job in jobs.values { job.resume() }
    }

    fileprivate func remove(_ id: UUID) { jobs[id] = nil }
}

/// One job's view of the application lifecycle.
@MainActor
final class BackgroundJob {
    let id = UUID()
    private weak var owner: BackgroundJobCoordinator?
    private let itemCount: Int
    fileprivate var grant: (any ContinuedProcessingGrant)?
    /// Bumped each time the job loses its right to run, so a failure can be told apart from one
    /// the suspension caused.
    fileprivate var interruptions = 0
    private var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
    private var cancelAttempt: (() -> Void)?

    fileprivate init(owner: BackgroundJobCoordinator, itemCount: Int) {
        self.owner = owner
        self.itemCount = itemCount
    }

    var hasGrant: Bool { grant != nil }
    var mayRun: Bool { grant != nil || owner?.isBackgrounded != true }
    /// The job is held until the app returns to the foreground.
    var isHeld: Bool { !waiters.isEmpty }

    /// Returns at once unless the app is backgrounded without a grant. Throws when cancelled.
    func waitUntilRunnable() async throws {
        while !mayRun {
            try Task.checkCancellation()
            let waiter = UUID()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled || mayRun {
                        continuation.resume()
                    } else {
                        waiters[waiter] = continuation
                    }
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.waiters.removeValue(forKey: waiter)?.resume()
                }
            }
        }
        try Task.checkCancellation()
    }

    /// Runs one item's work, and runs it again after the foreground return when a suspension or
    /// an expiration broke it. `work` must leave no partial output when it throws.
    func run<Success: Sendable>(
        _ work: @escaping @MainActor @Sendable () async throws -> Success
    ) async throws -> Success {
        while true {
            try await waitUntilRunnable()
            let before = interruptions
            let attempt = Task { @MainActor in try await work() }
            cancelAttempt = { attempt.cancel() }
            defer { cancelAttempt = nil }
            do {
                return try await withTaskCancellationHandler {
                    try await attempt.value
                } onCancel: {
                    attempt.cancel()
                }
            } catch {
                guard interruptions != before, !Task.isCancelled else { throw error }
            }
        }
    }

    func report(completed: Int) {
        grant?.report(completed: completed, total: itemCount)
    }

    func finish(success: Bool) {
        grant?.finish(success: success)
        grant = nil
        owner?.remove(id)
        resume()
    }

    /// The system took its time back: in the background the item in flight is abandoned.
    fileprivate func expire() {
        guard let expired = grant else { return }
        grant = nil
        expired.finish(success: false)
        guard owner?.isBackgrounded == true else { return }
        interruptions += 1
        cancelAttempt?()
    }

    fileprivate func resume() {
        let held = waiters.values
        waiters.removeAll()
        for continuation in held { continuation.resume() }
    }
}
