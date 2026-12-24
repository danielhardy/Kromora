import Foundation

/// Schedules work that competes for the user's attention.
///
/// The scheduler owns policy, not the work itself. Editor work has its own lane and can therefore
/// start while thumbnail workers are busy. Package I/O uses the same admission policy, but its
/// operation runs off the main actor so a copy, hash, rebuild, or validation cannot occupy the UI
/// executor. Thumbnail and package-I/O queues are deliberately bounded; a fast folder scan or
/// large-library rebuild cannot allocate one task per file and leave stale work waiting behind the
/// current photo.
@MainActor
final class ImageWorkScheduler {

    enum Priority: Int, CaseIterable, Sendable {
        case activeEditor = 0
        case comparison = 1
        case histogram = 2
        case adjacentFilmstrip = 3
        case visibleGrid = 4
        /// Import copy/hash work is below visible grid demand but ahead of idle maintenance.
        case packageIO = 5
        case background = 6
    }

    enum Lane: Sendable, Hashable {
        case editor
        case thumbnail
        /// All package reads and writes share this scheduler with rendering work.
        case packageIO
        /// Read-only hydration of persisted presentation frames for a visible window. Bounded
        /// independently of the single-writer package lane, and held while editor work is
        /// contended so a cache read never delays a visible edit.
        case frameRead
    }

    enum PackageIOLane: Sendable, Equatable {
        /// Lease renewal is latency-sensitive: it must be admitted ahead of ordinary package
        /// maintenance whenever the single package-I/O worker becomes available.
        case leaseHeartbeat
        case importCopyHash
        case indexRebuild
        case validation
        case maintenance

        var defaultPriority: Priority {
            switch self {
            case .leaseHeartbeat: return .packageIO
            case .importCopyHash: return .packageIO
            case .indexRebuild, .validation, .maintenance: return .background
            }
        }
    }

    /// The single terminal notification delivered for an admitted job.
    ///
    /// A job can leave the scheduler without its operation ever running (for example when a newer
    /// thumbnail evicts it). Callers that bridge a job to a continuation must be told about those
    /// paths as well as normal execution, otherwise the continuation can remain suspended forever.
    enum TerminalOutcome: Sendable, Equatable {
        case completed
        case cancelled
        case evicted
        case rejected
    }

    struct JobID: Hashable, Sendable {
        let rawValue: String

        init(_ rawValue: String) {
            self.rawValue = rawValue
        }
    }

    struct Configuration: Sendable, Equatable {
        var maxConcurrentThumbnails: Int = 4
        var maxQueuedThumbnails: Int = 24
        /// RenderEngine is actor-serialized. Keep only a small support backlog behind the newest
        /// visible request so inspector churn cannot accumulate actor messages.
        var maxQueuedEditorJobs: Int = 4
        /// Package commits remain serialized by the package writer. Copy/hash callers can opt into
        /// a larger value after measuring their volume, while maintenance defaults to one worker.
        var maxConcurrentPackageIO: Int = 1
        var maxQueuedPackageIO: Int = 32
        /// Persisted-frame reads are small and read-only; see `ThumbnailFrameReadPolicy`.
        var maxConcurrentFrameReads: Int = ThumbnailFrameReadPolicy.maxConcurrentReads
        var maxQueuedFrameReads: Int = 96

        static let `default` = Configuration()

        static func mobile(physicalMemory: UInt64) -> Configuration {
            let gigabyte = UInt64(1024 * 1024 * 1024)
            let tier = physicalMemory >= 12 * gigabyte ? 2 : physicalMemory >= 8 * gigabyte ? 1 : 0
            return Configuration(
                maxConcurrentThumbnails: [2, 3, 4][tier], maxQueuedThumbnails: [12, 18, 24][tier],
                maxQueuedEditorJobs: 2, maxConcurrentPackageIO: 1,
                maxQueuedPackageIO: 16, maxConcurrentFrameReads: [1, 2, 3][tier],
                maxQueuedFrameReads: [32, 48, 64][tier]
            )
        }

        func constrained(for conditions: ResourceConditions) -> Configuration {
            var result = self
            if conditions.memoryPressure {
                result.maxConcurrentThumbnails = min(result.maxConcurrentThumbnails, 1)
                result.maxQueuedThumbnails = min(result.maxQueuedThumbnails, 4)
                result.maxConcurrentFrameReads = min(result.maxConcurrentFrameReads, 1)
                result.maxQueuedFrameReads = min(result.maxQueuedFrameReads, 8)
            } else if conditions.thermalState >= .serious || conditions.lowPowerModeEnabled {
                result.maxConcurrentThumbnails = min(result.maxConcurrentThumbnails, 1)
                result.maxQueuedThumbnails = min(result.maxQueuedThumbnails, 8)
                result.maxConcurrentFrameReads = min(result.maxConcurrentFrameReads, 1)
                result.maxQueuedFrameReads = min(result.maxQueuedFrameReads, 16)
            }
            return result
        }
    }

    enum ThermalState: Int, Sendable, Comparable {
        case nominal, fair, serious, critical
        static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
    }

    struct ResourceConditions: Sendable, Equatable {
        var lowPowerModeEnabled = false
        var thermalState: ThermalState = .nominal
        var memoryPressure = false
        static let normal = ResourceConditions()

        var isConstrained: Bool {
            memoryPressure || lowPowerModeEnabled || thermalState >= .serious
        }
    }

    struct Admission: Sendable, Equatable {
        let id: JobID
        let lane: Lane
        let priority: Priority
    }

    typealias Operation = @MainActor @Sendable () async -> Void
    /// Package work must not inherit the main actor: filesystem, hashing, and validation work are
    /// explicitly outside the UI executor. The scheduler still delivers its terminal callback on
    /// the main actor.
    typealias PackageIOOperation = @Sendable () async -> Void
    typealias TerminalHandler = @MainActor @Sendable (TerminalOutcome) -> Void

    private enum ScheduledOperation {
        case mainActor(Operation)
        case packageIO(PackageIOOperation)
    }

    private struct Job {
        let id: JobID
        let lane: Lane
        var priority: Priority
        let sequence: UInt64
        let operation: ScheduledOperation
        let onTerminal: TerminalHandler
        /// A support job the user is visibly waiting on (an empty side-by-side Original pane).
        /// It is not evicted by a newer active-editor job and starts ahead of queued ones.
        var isPinned = false
        /// Work nothing on screen or the user is waiting for; dropped under resource pressure.
        var isSpeculative = false
        /// When the job was admitted to the queue. Its wait until start is the lane stall it saw.
        var enqueuedAt = ContinuousClock.now
    }

    /// Queue wait of admitted package-I/O jobs, from admission to the start of their operation. A
    /// writer that waits behind a running package pass shows up here. Every package-I/O job counts,
    /// including a maintenance pass's own resumption after it yields the lane.
    struct QueueWaitStatistics: Sendable, Equatable {
        private(set) var admissions = 0
        private(set) var total: Duration = .zero
        private(set) var maximum: Duration = .zero

        mutating func record(_ wait: Duration) {
            admissions += 1
            total += wait
            maximum = max(maximum, wait)
        }
    }

    private struct Running {
        let id: JobID
        let lane: Lane
        let priority: Priority
        let token: UInt64
        let task: Task<Void, Never>
        let onTerminal: TerminalHandler
        /// Set when a newer request replaced this operation through `supersede`. Only editor-lane
        /// work reads it; see `editorLaneAdmitsStart`.
        var isSuperseded = false
        var isSpeculative = false
    }

    private let baselineConfiguration: Configuration
    private var configuration: Configuration
    private(set) var resourceConditions = ResourceConditions.normal
    private var queued: [JobID: Job] = [:]
    private var running: [JobID: Running] = [:]
    /// Cancelled operations whose task has not yet returned, keyed by token. A cancelled job
    /// leaves `running` (its logical ID is immediately reusable and its caller is already told),
    /// but the physical operation may still be inside ImageIO, a GPU wait, or a package
    /// transaction. Draining work keeps counting against its lane's limit and against the
    /// shutdown barrier until the task actually finishes. The one exception is an editor-lane
    /// operation cancelled through `supersede`, which stops holding the editor lane (see
    /// `editorLaneAdmitsStart`) but still counts against the shutdown barrier.
    private var draining: [UInt64: Running] = [:]
    private var nextSequence: UInt64 = 0
    private var nextToken: UInt64 = 0

    private(set) var droppedThumbnailCount = 0
    private(set) var droppedPackageIOCount = 0
    private(set) var cancelledCount = 0
    private(set) var peakQueuedThumbnailCount = 0
    private(set) var peakQueuedPackageIOCount = 0
    private(set) var packageIOQueueWait = QueueWaitStatistics()
    /// Number of package jobs that were ready but deliberately held behind editor contention.
    /// This is useful telemetry as well as a fairness-test seam.
    private(set) var yieldedPackageIOCount = 0
    /// The most recent admissions, capped at `maximumRetainedAdmissions`. Cumulative totals live in
    /// `admissionCount` and `admissionCounts` and keep growing after old records are dropped.
    private(set) var admissionLog: [Admission] = []
    private(set) var admissionCount = 0
    private(set) var admissionCounts: [Lane: Int] = [:]
    static let maximumRetainedAdmissions = 256

    private func recordAdmission(_ admission: Admission) {
        admissionCount += 1
        admissionCounts[admission.lane, default: 0] += 1
        admissionLog.append(admission)
        if admissionLog.count > Self.maximumRetainedAdmissions {
            admissionLog.removeFirst(admissionLog.count - Self.maximumRetainedAdmissions)
        }
    }

    init(configuration: Configuration? = nil) {
        #if os(iOS)
            let base =
                configuration
                ?? Configuration.mobile(physicalMemory: ProcessInfo.processInfo.physicalMemory)
        #else
            let base = configuration ?? .default
        #endif
        let selected = Configuration(
            maxConcurrentThumbnails: max(0, base.maxConcurrentThumbnails),
            maxQueuedThumbnails: max(0, base.maxQueuedThumbnails),
            maxQueuedEditorJobs: max(0, base.maxQueuedEditorJobs),
            maxConcurrentPackageIO: max(0, base.maxConcurrentPackageIO),
            maxQueuedPackageIO: max(0, base.maxQueuedPackageIO),
            maxConcurrentFrameReads: max(0, base.maxConcurrentFrameReads),
            maxQueuedFrameReads: max(0, base.maxQueuedFrameReads)
        )
        self.baselineConfiguration = selected
        self.configuration = selected
    }

    /// Apply runtime pressure. While constrained, work its caller declared speculative is
    /// cancelled and refused. Priority does not identify it: a visible grid cell far from the
    /// selection is `.background`, so visible and user-requested work is never cancelled here.
    func updateResourceConditions(_ conditions: ResourceConditions) {
        resourceConditions = conditions
        configuration = baselineConfiguration.constrained(for: conditions)
        if conditions.isConstrained {
            let speculative =
                queued.values.filter(\.isSpeculative).map(\.id)
                + running.values.filter(\.isSpeculative).map(\.id)
            for id in speculative { cancel(id: id, countAsCancellation: true) }
        }
        pump()
    }

    var pendingCount: Int { queued.count }

    var pendingThumbnailCount: Int {
        queued.values.filter { $0.lane == .thumbnail }.count
    }

    var pendingEditorCount: Int {
        queued.values.filter { $0.lane == .editor }.count
    }

    var pendingPackageIOCount: Int {
        queued.values.filter { $0.lane == .packageIO }.count
    }

    var pendingFrameReadCount: Int {
        queued.values.filter { $0.lane == .frameRead }.count
    }

    var runningFrameReadCount: Int {
        running.values.filter { $0.lane == .frameRead }.count
    }

    /// Cancelled operations still executing. They hold their lane slot until they return, except
    /// superseded editor work (see `supersede`).
    var drainingCount: Int { draining.count }

    /// Operations that are physically executing in `lane`, whether or not they are still wanted.
    private func physicalCount(in lane: Lane) -> Int {
        running.values.filter { $0.lane == lane }.count
            + draining.values.filter { $0.lane == lane }.count
    }

    /// Superseded editor operations that may still be physically running beside the next editor
    /// operation. With one of them outstanding a new operation may start; with two it must wait.
    static let maximumSupersededEditorOverlap = 2

    /// The editor lane runs one live operation. Work cancelled by `cancel` (or a same-ID replacement)
    /// keeps the lane until it returns. Work cancelled by `supersede` is bounded by
    /// `maximumSupersededEditorOverlap` instead, so the newest request does not wait for it.
    private var editorLaneAdmitsStart: Bool {
        guard !running.values.contains(where: { $0.lane == .editor }) else { return false }
        let editorDraining = draining.values.filter { $0.lane == .editor }
        guard !editorDraining.contains(where: { !$0.isSuperseded }) else { return false }
        return editorDraining.count < Self.maximumSupersededEditorOverlap
    }

    /// Jobs a frame read was ready for but held behind editor contention.
    private(set) var yieldedFrameReadCount = 0
    private(set) var peakRunningFrameReadCount = 0

    var runningCount: Int { running.count }

    var runningThumbnailCount: Int {
        running.values.filter { $0.lane == .thumbnail }.count
    }

    var runningPackageIOCount: Int {
        running.values.filter { $0.lane == .packageIO }.count
    }

    var canQueueThumbnail: Bool {
        physicalCount(in: .thumbnail) < configuration.maxConcurrentThumbnails
            || pendingThumbnailCount < configuration.maxQueuedThumbnails
    }

    var canQueuePackageIO: Bool {
        physicalCount(in: .packageIO) < configuration.maxConcurrentPackageIO
            || pendingPackageIOCount < configuration.maxQueuedPackageIO
    }

    var isIdle: Bool { queued.isEmpty && running.isEmpty && draining.isEmpty }

    /// Add or replace a job. Replacing a running job cancels it before the new value is admitted.
    @discardableResult
    func enqueue(
        id: JobID,
        lane: Lane,
        priority: Priority,
        pinned: Bool = false,
        speculative: Bool = false,
        onTerminal: @escaping TerminalHandler = { _ in },
        operation: @escaping Operation
    ) -> Bool {
        cancel(id: id, countAsCancellation: false)
        if speculative && resourceConditions.isConstrained {
            onTerminal(.rejected)
            return false
        }

        nextSequence &+= 1
        let job = Job(
            id: id, lane: lane, priority: priority, sequence: nextSequence,
            operation: .mainActor(operation), onTerminal: onTerminal, isPinned: pinned,
            isSpeculative: speculative
        )

        if lane == .thumbnail {
            guard configuration.maxConcurrentThumbnails > 0 else {
                droppedThumbnailCount += 1
                onTerminal(.rejected)
                return false
            }
            guard
                configuration.maxQueuedThumbnails > 0
                    || physicalCount(in: .thumbnail) < configuration.maxConcurrentThumbnails
            else {
                droppedThumbnailCount += 1
                onTerminal(.rejected)
                return false
            }
            guard admitThumbnail(job) else {
                onTerminal(.rejected)
                return false
            }
        } else {
            guard admitEditor(job) else {
                onTerminal(.rejected)
                return false
            }
        }
        let admitted = queued[job.id] != nil
        if admitted || running[job.id] != nil {
            recordAdmission(Admission(id: job.id, lane: lane, priority: priority))
        }
        updatePeakQueue()
        pump()
        return admitted || running[job.id] != nil
    }

    /// Admit package I/O through the shared scheduler.
    ///
    /// Import copy/hash work has a priority just below visible-grid work. Rebuild, validation, and
    /// maintenance default to idle background priority. A caller may supply a different priority
    /// for a narrowly-scoped user action, but package work can never use the editor lane by
    /// accident because this API requires a non-main-actor operation.
    @discardableResult
    func enqueuePackageIO(
        id: JobID,
        lane packageIOLane: PackageIOLane,
        priority: Priority? = nil,
        onTerminal: @escaping TerminalHandler = { _ in },
        operation: @escaping PackageIOOperation
    ) -> Bool {
        cancel(id: id, countAsCancellation: false)

        nextSequence &+= 1
        let job = Job(
            id: id, lane: .packageIO,
            priority: priority ?? packageIOLane.defaultPriority, sequence: nextSequence,
            operation: .packageIO(operation), onTerminal: onTerminal
        )

        guard configuration.maxConcurrentPackageIO > 0 else {
            droppedPackageIOCount += 1
            onTerminal(.rejected)
            return false
        }
        guard
            configuration.maxQueuedPackageIO > 0
                || physicalCount(in: .packageIO) < configuration.maxConcurrentPackageIO
        else {
            droppedPackageIOCount += 1
            onTerminal(.rejected)
            return false
        }
        guard admitPackageIO(job) else {
            onTerminal(.rejected)
            return false
        }

        let admitted = queued[job.id] != nil
        if admitted || running[job.id] != nil {
            recordAdmission(Admission(id: job.id, lane: .packageIO, priority: job.priority))
        }
        updatePeakQueue()
        pump()
        return admitted || running[job.id] != nil
    }

    /// Admit one persisted-frame read. The operation runs off the main actor; its terminal callback
    /// is delivered on it. Reads never block the editor lane: they wait while editor work is queued
    /// or running, and otherwise run up to `maxConcurrentFrameReads` at a time in priority order.
    @discardableResult
    func enqueueFrameRead(
        id: JobID,
        priority: Priority = .visibleGrid,
        speculative: Bool = false,
        onTerminal: @escaping TerminalHandler = { _ in },
        operation: @escaping PackageIOOperation
    ) -> Bool {
        cancel(id: id, countAsCancellation: false)
        if speculative && resourceConditions.isConstrained {
            onTerminal(.rejected)
            return false
        }

        nextSequence &+= 1
        let job = Job(
            id: id, lane: .frameRead, priority: priority, sequence: nextSequence,
            operation: .packageIO(operation), onTerminal: onTerminal, isSpeculative: speculative
        )
        guard configuration.maxConcurrentFrameReads > 0 else {
            onTerminal(.rejected)
            return false
        }
        let pending = queued.values.filter { $0.lane == .frameRead }
        if pending.count >= configuration.maxQueuedFrameReads,
            let worst = pending.max(by: { precedes($0, $1) })
        {
            guard precedes(job, worst) else {
                onTerminal(.rejected)
                return false
            }
            queued.removeValue(forKey: worst.id)
            worst.onTerminal(.evicted)
        }
        queued[job.id] = job
        recordAdmission(Admission(id: job.id, lane: .frameRead, priority: priority))
        pump()
        return queued[job.id] != nil || running[job.id] != nil
    }

    /// Change a queued job's priority without restarting it. Running work is left alone when it is
    /// still useful; callers can use `cancel` for work that has scrolled out of relevance.
    func updatePriority(for id: JobID, to priority: Priority) {
        guard var job = queued[id] else { return }
        job.priority = priority
        queued[id] = job
        pump()
    }

    func contains(_ id: JobID) -> Bool {
        queued[id] != nil || running[id] != nil
    }

    func cancel(id: JobID) {
        cancel(id: id, countAsCancellation: true)
        pump()
    }

    /// Remove a job without immediately starting another queued operation. This lets a caller
    /// replace support work and enqueue a visible edit as one admission decision.
    func cancel(id: JobID, pump: Bool) {
        cancel(id: id, countAsCancellation: true)
        if pump { self.pump() }
    }

    /// Cancels one admitted operation and waits for an operation that had already entered its
    /// detached body. This is the per-job teardown barrier used by the package lease heartbeat;
    /// releasing the lock before this returns could allow a late renewal to touch a new owner.
    func cancelAndWait(id: JobID) async {
        cancel(id: id, countAsCancellation: true)
        pump()
        let drainingTasks = draining.values.filter { $0.id == id }.map(\.task)
        for task in drainingTasks {
            await task.value
        }
    }

    func cancel(ids: Set<JobID>) {
        for id in ids {
            cancel(id: id, countAsCancellation: true)
        }
        pump()
    }

    /// Cancel editor-lane operations that a newer request has replaced, without making that request
    /// wait for them to return.
    ///
    /// `cancel` keeps a cancelled operation's lane slot until its task returns. For a render parked
    /// in a non-cancellable GPU or Vision wait, that holds the visible lane for the photo the user
    /// has already left. A superseded operation's result is fenced by its caller, so it no longer
    /// counts against the lane: the newest request may start beside it. Only one superseded
    /// operation may be outstanding when a new one starts, which bounds the editor lane to two
    /// physical renders however quickly the user moves. The shutdown barrier still waits for them.
    func supersede(ids: Set<JobID>, pump: Bool = true) {
        for id in ids {
            cancel(id: id, countAsCancellation: true, superseded: true)
        }
        if pump { self.pump() }
    }

    func cancelAll() {
        let ids = Set(queued.keys).union(running.keys)
        cancel(ids: ids)
    }

    /// Cancel every admitted operation and wait for work that had already entered its operation.
    ///
    /// `cancelAll()` alone is not a teardown barrier: an operation may be inside a renderer or
    /// another framework call that only observes cancellation when it returns. Callers that are
    /// about to remove a fixture must await this method so that the operation cannot touch the old
    /// source after cleanup.
    func cancelAllAndWait() async {
        while !isIdle {
            cancelAll()
            // Snapshot after cancelling so the barrier covers work cancelled earlier as well.
            let activeTasks = draining.values.map(\.task)
            for task in activeTasks {
                await task.value
            }
        }
    }

    private func cancel(id: JobID, countAsCancellation: Bool, superseded: Bool = false) {
        if let job = queued.removeValue(forKey: id) {
            if countAsCancellation { cancelledCount += 1 }
            job.onTerminal(.cancelled)
            return
        }
        if var active = running.removeValue(forKey: id) {
            active.task.cancel()
            if countAsCancellation { cancelledCount += 1 }
            // Task.cancel() is only a request: the operation may still be inside ImageIO, a GPU
            // wait, a copy, fsync, or transaction rollback. Every lane therefore keeps its slot
            // (and its place in the shutdown barrier) in `draining` until the task returns, so a
            // replacement cannot overlap it and the advertised limits hold. The exception is an
            // explicitly superseded editor operation; see `supersede`.
            active.isSuperseded = superseded
            draining[active.token] = active
            // Package writers hold their terminal callback until the task has really exited:
            // a caller that reacts to it (releasing a lock, starting the next writer) must not
            // overlap a rollback. Other lanes mutate no package state, so their callers are told
            // promptly and may start replacement work, which queues behind the draining slot.
            if active.lane != .packageIO {
                active.onTerminal(.cancelled)
            }
        }
    }

    private func admitThumbnail(_ job: Job) -> Bool {
        let pending = queued.values.filter { $0.lane == .thumbnail }
        // `pending` is only empty here when `maxQueuedThumbnails == 0` — the caller already
        // confirmed there is running capacity in that case, so there is nothing to evict and the
        // job should be queued (transiently) for `pump()` to pick straight up.
        if pending.count >= configuration.maxQueuedThumbnails,
            let worst = pending.max(by: { precedes($0, $1) })
        {
            guard precedes(job, worst) else {
                droppedThumbnailCount += 1
                return false
            }
            queued.removeValue(forKey: worst.id)
            droppedThumbnailCount += 1
            worst.onTerminal(.evicted)
        }
        queued[job.id] = job
        return true
    }

    private func admitPackageIO(_ job: Job) -> Bool {
        let pending = queued.values.filter { $0.lane == .packageIO }
        if pending.count >= configuration.maxQueuedPackageIO,
            let worst = pending.max(by: { precedes($0, $1) })
        {
            guard precedes(job, worst) else {
                droppedPackageIOCount += 1
                return false
            }
            queued.removeValue(forKey: worst.id)
            droppedPackageIOCount += 1
            worst.onTerminal(.evicted)
        }
        queued[job.id] = job
        return true
    }

    private(set) var droppedEditorCount = 0

    var runningEditorCount: Int {
        running.values.filter { $0.lane == .editor }.count
    }

    private func admitEditor(_ job: Job) -> Bool {
        // Once a visible edit arrives, queued histogram/comparison/prefetch work is obsolete. It
        // will be re-admitted after the frame is presented if it is still relevant.
        if job.priority == .activeEditor {
            let supportIDs = queued.values
                .filter { $0.lane == .editor && $0.priority != .activeEditor && !$0.isPinned }
                .map(\.id)
            for id in supportIDs {
                guard let support = queued.removeValue(forKey: id) else { continue }
                droppedEditorCount += 1
                support.onTerminal(.evicted)
            }
        }

        guard configuration.maxQueuedEditorJobs > 0 || editorLaneAdmitsStart else {
            droppedEditorCount += 1
            return false
        }
        let pending = queued.values.filter { $0.lane == .editor }
        if pending.count >= configuration.maxQueuedEditorJobs,
            let worst = pending.max(by: { precedes($0, $1) })
        {
            guard precedes(job, worst) else {
                droppedEditorCount += 1
                return false
            }
            queued.removeValue(forKey: worst.id)
            droppedEditorCount += 1
            worst.onTerminal(.evicted)
        }
        queued[job.id] = job
        return true
    }

    private func pump() {
        while let next = nextAdmissibleJob() {
            queued.removeValue(forKey: next.id)
            nextToken &+= 1
            let token = nextToken
            let task: Task<Void, Never>
            switch next.operation {
            case .mainActor(let operation):
                task = Task { @MainActor [weak self, operation] in
                    guard !Task.isCancelled else {
                        self?.finished(id: next.id, token: token, outcome: .cancelled)
                        return
                    }
                    await operation()
                    self?.finished(
                        id: next.id, token: token,
                        outcome: Task.isCancelled ? .cancelled : .completed
                    )
                }
            case .packageIO(let operation):
                if next.lane == .packageIO {
                    packageIOQueueWait.record(next.enqueuedAt.duration(to: .now))
                }
                task = Task.detached { [weak self, operation] in
                    guard !Task.isCancelled else {
                        await MainActor.run {
                            self?.finished(id: next.id, token: token, outcome: .cancelled)
                        }
                        return
                    }
                    await operation()
                    let outcome: TerminalOutcome = Task.isCancelled ? .cancelled : .completed
                    await MainActor.run {
                        self?.finished(id: next.id, token: token, outcome: outcome)
                    }
                }
            }
            running[next.id] = Running(
                id: next.id, lane: next.lane, priority: next.priority, token: token, task: task,
                onTerminal: next.onTerminal, isSpeculative: next.isSpeculative
            )
            peakRunningFrameReadCount = max(peakRunningFrameReadCount, physicalCount(in: .frameRead))
        }
    }

    private func nextAdmissibleJob() -> Job? {
        let candidates = queued.values
            .filter { job in
                switch job.lane {
                case .editor:
                    return editorLaneAdmitsStart
                case .thumbnail:
                    return physicalCount(in: .thumbnail) < configuration.maxConcurrentThumbnails
                case .frameRead:
                    return physicalCount(in: .frameRead) < configuration.maxConcurrentFrameReads
                        && !isEditorContended
                case .packageIO:
                    return physicalCount(in: .packageIO) < configuration.maxConcurrentPackageIO
                        // A user-requested import must be able to finish while a render is
                        // deliberately gated (for example during a source switch). Background
                        // index/maintenance work still yields to editor demand below.
                        && (job.priority == .packageIO || !isEditorContended)
                }
            }
        if candidates.isEmpty,
            queued.values.contains(where: { $0.lane == .packageIO }),
            isEditorContended
        {
            yieldedPackageIOCount += 1
        }
        if isEditorContended,
            queued.values.contains(where: { $0.lane == .frameRead }),
            physicalCount(in: .frameRead) < configuration.maxConcurrentFrameReads
        {
            yieldedFrameReadCount += 1
        }
        return candidates.min(by: precedes)
    }

    /// A package worker yields to both editor-lane work and active thumbnails. The latter matters
    /// for an edited badge or selected grid cell, which is intentionally scheduled as a thumbnail
    /// job but still represents visible editor demand.
    private var isEditorContended: Bool {
        queued.values.contains { $0.lane == .editor || $0.priority == .activeEditor }
            || running.values.contains { $0.lane == .editor || $0.priority == .activeEditor }
            || draining.values.contains { $0.lane == .editor || $0.priority == .activeEditor }
    }

    private func precedes(_ lhs: Job, _ rhs: Job) -> Bool {
        if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
        if lhs.priority != rhs.priority { return lhs.priority.rawValue < rhs.priority.rawValue }
        return lhs.sequence < rhs.sequence
    }

    private func updatePeakQueue() {
        peakQueuedThumbnailCount = max(peakQueuedThumbnailCount, pendingThumbnailCount)
        peakQueuedPackageIOCount = max(peakQueuedPackageIOCount, pendingPackageIOCount)
    }

    private func finished(id: JobID, token: UInt64, outcome: TerminalOutcome) {
        if let drained = draining.removeValue(forKey: token) {
            // The caller of a cancelled thumbnail/editor/frame-read job was notified at cancel
            // time; only package I/O defers its notification to here.
            if drained.lane == .packageIO { drained.onTerminal(.cancelled) }
            pump()
            return
        }
        guard running[id]?.token == token else { return }
        let active = running.removeValue(forKey: id)
        active?.onTerminal(outcome)
        pump()
    }
}
